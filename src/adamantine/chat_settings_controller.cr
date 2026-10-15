require "json"
require "crystal_tui"

require "./chat_submission"
require "./chat_navigation_controller"
require "./chat_provider_config"
require "./chat_provider_transport"
require "./settings_config"
require "./editable_input"
require "./editable_input_renderer"

module Adamantine
  class ChatUiReviewCapture
    getter approval : Chat::SubmissionReview
    getter provider_json : String
    getter lifetime_revision : UInt64
    getter composer : Chat::Composer
    getter composer_text : String
    getter composer_revision : UInt64
    getter composer_cursor : Tuple(Int32, Int32)
    getter composer_selection : Tuple(Int32, Int32, Int32, Int32)?
    getter source_buffer : OpenBuffer?
    getter source_editor : Tui::TextEditor?
    getter source_version : Int32?
    getter source_reference : EditorToolsController::BufferReference?
    getter source_coordinates : Tuple(Int32, Int32, Int32, Int32)?
    getter source_selection_epoch : UInt64?
    getter source_relative_path : String?
    getter view_epoch : UInt64
    getter editor_group : Tui::TabbedPanel
    getter group : Int32
    getter source_reference_id : String?
    getter source_reference_revision : String?
    getter source_modified : Bool?
    getter lua_entry : LuaScripts::Entry?
    getter lua_source : String?

    def initialize(@approval : Chat::SubmissionReview, provider_json : String,
                   @lifetime_revision : UInt64, @composer : Chat::Composer,
                   composer_text : String, @composer_revision : UInt64,
                   @composer_cursor : Tuple(Int32, Int32),
                   @composer_selection : Tuple(Int32, Int32, Int32, Int32)?,
                   @source_buffer : OpenBuffer?, @source_editor : Tui::TextEditor?,
                   @source_version : Int32?,
                   @source_reference : EditorToolsController::BufferReference?,
                   @source_coordinates : Tuple(Int32, Int32, Int32, Int32)?,
                   @source_selection_epoch : UInt64?,
                   source_relative_path : String?, @view_epoch : UInt64,
                   @editor_group : Tui::TabbedPanel, @group : Int32,
                   source_reference_id : String?, source_reference_revision : String?,
                   @source_modified : Bool?,
                   @lua_entry : LuaScripts::Entry?, lua_source : String?)
      @provider_json = provider_json.dup
      @composer_text = composer_text.dup
      @source_relative_path = source_relative_path.try(&.dup)
      @source_reference_id = source_reference_id.try(&.dup)
      @source_reference_revision = source_reference_revision.try(&.dup)
      @lua_source = lua_source.try(&.dup)
    end
  end

  # Immutable action-time source fence. The frozen SubmissionContext is the
  # only source text later reviewed; current editor state is metadata-checked
  # before opening and approving Send review, never silently recaptured.
  class ChatContextPreparation
    getter context : Chat::SubmissionContext
    getter tool_context : EditorTools::Context
    getter buffer : OpenBuffer
    getter editor : EditingTextEditor
    getter reference : EditorToolsController::BufferReference
    getter reference_id : String
    getter reference_revision : String
    getter coordinates : Tuple(Int32, Int32, Int32, Int32)?
    getter selection_epoch : UInt64?
    getter buffer_version : Int32
    getter relative_path : String
    getter root_identity : String
    getter view_epoch : UInt64
    getter editor_group : Tui::TabbedPanel
    getter group : Int32
    getter modified : Bool
    getter stale : Bool

    def initialize(@context : Chat::SubmissionContext,
                   @tool_context : EditorTools::Context,
                   @buffer : OpenBuffer,
                   @editor : EditingTextEditor,
                   @reference : EditorToolsController::BufferReference,
                   reference_id : String, reference_revision : String,
                   @coordinates : Tuple(Int32, Int32, Int32, Int32)?,
                   @selection_epoch : UInt64?, @buffer_version : Int32,
                   relative_path : String, root_identity : String,
                   @view_epoch : UInt64, @editor_group : Tui::TabbedPanel,
                   @group : Int32, @modified : Bool, @stale : Bool = false)
      @reference_id = reference_id.dup
      @reference_revision = reference_revision.dup
      @relative_path = relative_path.dup
      @root_identity = root_identity.dup
    end

    def with_context(context : Chat::SubmissionContext) : ChatContextPreparation
      ChatContextPreparation.new(context, @tool_context, @buffer, @editor,
        @reference, @reference_id, @reference_revision, @coordinates,
        @selection_epoch, @buffer_version, @relative_path, @root_identity,
        @view_epoch, @editor_group, @group, @modified, @stale)
    end

    def mark_stale : Nil
      @stale = true
    end
  end

  module ChatSettingsController
    CHAT_REVIEW_MODE           = InputModeController::InputMode::ChatReview
    CHAT_SETTINGS_MODE         = InputModeController::InputMode::ChatSettings
    CHAT_SETTINGS_FIELD_LABELS = [
      "Enabled",
      "Endpoint",
      "Model",
      "Credential env var",
      "Max output tokens/round",
      "Reasoning effort (blank: provider default)",
    ]

    @chat_provider_config : Chat::ProviderConfig = Chat::ProviderConfig.new
    @chat_provider_revision : UInt64 = 0_u64
    @chat_injected_transport = false
    @chat_approved_tool_context : Chat::SubmissionContext? = nil
    @chat_approved_tool_root_identity : String? = nil
    @chat_approved_selection_epoch : UInt64? = nil
    @chat_context_mode : Chat::ContextMode = Chat::ContextMode::None
    @chat_settings_open = false
    @chat_settings_overlay : Tui::OverlayRenderer? = nil
    @chat_settings_fields = [] of EditableInput
    @chat_settings_index = 0
    @chat_settings_error : String? = nil
    @chat_review_capture : ChatUiReviewCapture? = nil
    @chat_context_preparation : ChatContextPreparation? = nil
    @chat_navigation_preparation : ChatNavigationPreparation? = nil
    @chat_review_overlay : Tui::OverlayRenderer? = nil
    @chat_review_scroll = 0
    @chat_review_lines = [] of String

    def chat_settings_action : Bool
      open_chat_settings
      true
    end

    def chat_context_action : Bool
      open_chat_context_menu
      true
    end

    def chat_explain_selection_action : Bool
      prepare_chat_context_action(Chat::ContextMode::Selection,
        "Explain the selected code.")
    end

    def chat_propose_fix_action : Bool
      prepare_chat_context_action(Chat::ContextMode::SelectionProposals,
        "Propose a fix for the selected code.")
    end

    private def prepare_chat_context_action(mode : Chat::ContextMode,
                                            prompt : String) : Bool
      if reason = chat_context_action_unavailable_reason(mode)
        @status_log.warning(reason)
        mark_dirty!
        return false
      end
      unless preparation = capture_chat_context_preparation(mode, include_lua_grant: false)
        reason = chat_context_unavailable_reason(mode) ||
                 "Editor context changed; select the source again."
        @status_log.warning(reason)
        mark_dirty!
        return false
      end

      # Commit all action state only after capture succeeds. Existing composer
      # text and its undo history are intentionally left untouched.
      @chat_navigation_preparation = nil
      retire_chat_navigation_turn
      @chat_context_preparation = preparation
      @chat_context_mode = mode
      clear_chat_lua_script_selection
      @chat_panel.not_nil!.context_label = chat_context_header_label(mode)
      composer = @chat_panel.not_nil!.composer
      composer.insert_text(prompt) if composer.text.empty?
      chat_focus_action
      @status_log.info("Chat draft prepared for #{chat_context_header_label(mode)}; review before sending")
      true
    rescue
      @status_log.warning("Chat context action could not prepare a safe draft")
      mark_dirty!
      false
    end

    private def chat_context_action_unavailable_reason(mode : Chat::ContextMode) : String?
      if reason = chat_context_unavailable_reason(mode)
        return reason
      end
      return "Finish or reject the pending Chat proposal first" if chat_manual_proposal_pending?
      return "Wait for the current Chat request to finish" if @chat_frontend.try(&.active?)
      return "Close the Chat send review first" if @chat_review_capture
      return "Close Chat settings first" if @chat_settings_open
      return "Cancel the active local Lua script first" if lua_script_active?
      return "Close the local Lua review first" if lua_script_review_active?
      return "Wait for the Lua worker to finish" if lua_execution_busy?
      mode_now = active_input_mode
      allowed = mode_now.normal? || mode_now.command_palette? || mode_now.context_menu?
      return "Close the active modal before preparing a Chat action" unless allowed
      nil
    rescue
      "Chat context action is unavailable"
    end

    private def chat_manual_proposal_pending? : Bool
      !@chat_edit_staged_proposal.nil? || @lsp_popup.chat_proposal_open?
    end

    def chat_context_summary : String
      preparation = @chat_context_preparation
      navigation = @chat_navigation_preparation
      mode = preparation.try(&.context.mode) || navigation.try(&.context.mode) || @chat_context_mode
      mode_label = chat_context_header_label(mode)
      unavailable = if mode.project_navigation?
                      navigation.nil?
                    elsif mode.project_navigation_read?
                      preparation.nil?
                    else
                      !preparation && !mode.none?
                    end
      stale = if mode.project_navigation?
                navigation && (navigation.not_nil!.stale || !chat_navigation_preparation_current?(navigation.not_nil!))
              else
                preparation && (preparation.not_nil!.stale || chat_context_preparation_cheaply_stale?(preparation.not_nil!))
              end
      state = if unavailable
                " · UNAVAILABLE"
              elsif stale
                " · STALE"
              else
                ""
              end
      script = if mode.navigation_context?
                 "Unavailable"
               else
                 chat_context_summary_component(chat_lua_selected_entry.try(&.name) || "None", 32)
               end
      details = if mode.project_navigation?
                  " · project paths and live-buffer metadata only; opens/focuses may change the visible file"
                elsif mode.project_navigation_read? && preparation
                  frozen = preparation.not_nil!
                  context = frozen.context
                  path_text = chat_context_summary_component(frozen.relative_path, 96)
                  " · exact buffer #{path_text} · ID #{context.buffer_id} · revision #{context.revision}"
                elsif mode.none? || !preparation
                  ""
                else
                  context = preparation.not_nil!.context
                  path = context.source_path || preparation.not_nil!.relative_path
                  range = context.source_range
                  range_text = range.try do |value|
                    "#{value.start_line}:#{value.start_column}–#{value.end_line}:#{value.end_column}"
                  end
                  path_text = chat_context_summary_component(path, 96)
                  range_suffix = range_text ? " · #{range_text.not_nil!}" : ""
                  "#{range_suffix} · #{path_text}"
                end
      summary = "#{mode_label}#{state} · Lua:#{script}#{details}"
      Tui::Unicode.truncate(summary, 200)
    rescue
      "#{chat_context_header_label(@chat_context_mode)} · Lua:None · STALE"
    end

    private def chat_context_summary_component(value : String, max_codepoints : Int32) : String
      bounded = String.build do |output|
        count = 0
        value.each_char do |char|
          break if count >= max_codepoints
          output << char
          count += 1
        end
      end
      chat_safe_display(bounded).strip
    end

    private def update_chat_context_preparation_lua_selection(entry : LuaScripts::Entry?) : Bool
      preparation = @chat_context_preparation
      return false unless preparation
      source = preparation.not_nil!.context
      return false if source.mode.navigation_context?
      grant = if selected = entry
                Chat::LuaScriptGrant.new(selected.id, selected.name, selected.digest,
                  chat_lua_effective_capabilities(selected, source.mode))
              end
      context = Chat::SubmissionContext.new(source.mode, source.label, source.text,
        source.buffer_id, source.revision, grant,
        source_path: source.source_path, source_range: source.source_range)
      @chat_context_preparation = preparation.not_nil!.with_context(context)
      true
    rescue
      false
    end

    private def clear_chat_context_preparation_for_new_conversation : Nil
      clear_chat_lua_script_selection
      @chat_context_preparation = nil
      @chat_navigation_preparation = nil
      @chat_approved_navigation = nil
      retire_chat_navigation_turn
      @chat_context_mode = Chat::ContextMode::None
      @chat_panel.not_nil!.context_label = "None"
    end

    private def chat_context_preparation_cheaply_stale?(preparation : ChatContextPreparation) : Bool
      return true unless @editor_tools_epoch == preparation.tool_context.epoch
      return true unless @chat_edit_view_epoch == preparation.view_epoch
      return true unless @active_editor_group == preparation.group
      return true unless active_editor_tabs.same?(preparation.editor_group)
      return true unless active_buffer_internal.try(&.same?(preparation.buffer))
      return true unless active_editor_internal.try(&.same?(preparation.editor))
      return true unless preparation.buffer.version == preparation.buffer_version
      return true unless preparation.buffer.views.any? { |view| view.same?(preparation.editor) }
      if preparation.context.mode.selection? || preparation.context.mode.selection_proposals?
        return true if preparation.editor.chat_selection_epoch_exhausted?
        return true unless preparation.editor.chat_selection_epoch == preparation.selection_epoch
        return true unless preparation.editor.chat_selection_coordinates == preparation.coordinates
      end
      false
    rescue
      true
    end

    private def initialize_chat_provider(transport : Chat::Transport?) : Nil
      @chat_injected_transport = !transport.nil?
      @chat_provider_config = SettingsConfig.load_chat(@keymap_path,
        ->(message : String) { @status_log.warning(message) })
      @chat_provider_revision &+= 1_u64
      return if @chat_injected_transport
      @chat_frontend.not_nil!.replace_transport(Chat::ProviderTransport.new(@chat_provider_config))
    end

    private def chat_provider_transport_changed(config : Chat::ProviderConfig) : Nil
      revoke_chat_edit_proposal("Chat proposed edits were discarded because provider settings changed")
      retire_chat_navigation_turn
      @chat_provider_config = config
      @chat_provider_revision &+= 1_u64
      unless @chat_injected_transport
        @chat_frontend.not_nil!.replace_transport(Chat::ProviderTransport.new(config))
      else
        # A settings operation is still a review-lifetime boundary for an
        # injected transport, while its local control seam remains installed.
        @chat_frontend.not_nil!.retire_context
        @chat_frontend.not_nil!.clear_exportable_history
      end
      mark_dirty!
    end

    private def chat_external_transport? : Bool
      @chat_frontend.try(&.external?) || false
    end

    private def open_chat_context_menu : Nil
      return if close_confirmation_active? || external_review_active? || recovery_review_active?
      actions = [] of LspContextAction
      actions << LspContextAction.new("None", "", -> { choose_chat_context(Chat::ContextMode::None) })
      actions << LspContextAction.new("Selection", "", -> { choose_chat_context(Chat::ContextMode::Selection) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::Selection) })
      actions << LspContextAction.new("Active buffer", "", -> { choose_chat_context(Chat::ContextMode::ActiveBuffer) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::ActiveBuffer) })
      actions << LspContextAction.new("Buffer read tools", "", -> { choose_chat_context(Chat::ContextMode::BufferTools) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::BufferTools) })
      actions << LspContextAction.new("Selection proposals (read + propose)", "", -> { choose_chat_context(Chat::ContextMode::SelectionProposals) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::SelectionProposals) })
      actions << LspContextAction.new("Whole-file proposals", "", -> { choose_chat_context(Chat::ContextMode::BufferProposals) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::BufferProposals) })
      actions << LspContextAction.new("Buffer read tools + Lua…", "", -> { open_chat_lua_picker_for_context(Chat::ContextMode::BufferTools) },
        -> { chat_lua_context_shortcut_unavailable_reason(Chat::ContextMode::BufferTools) })
      actions << LspContextAction.new("Selection proposals + Lua…", "", -> { open_chat_lua_picker_for_context(Chat::ContextMode::SelectionProposals) },
        -> { chat_lua_context_shortcut_unavailable_reason(Chat::ContextMode::SelectionProposals) })
      actions << LspContextAction.new("Whole-file proposals + Lua…", "", -> { open_chat_lua_picker_for_context(Chat::ContextMode::BufferProposals) },
        -> { chat_lua_context_shortcut_unavailable_reason(Chat::ContextMode::BufferProposals) })
      actions << LspContextAction.new("Project navigation", "", -> { choose_chat_context(Chat::ContextMode::ProjectNavigation) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::ProjectNavigation) })
      actions << LspContextAction.new("Project navigation + read", "", -> { choose_chat_context(Chat::ContextMode::ProjectNavigationRead) },
        -> { chat_context_unavailable_reason(Chat::ContextMode::ProjectNavigationRead) })
      open_context_menu("Chat context", actions)
    end

    private def choose_chat_context(mode : Chat::ContextMode) : Nil
      if mode.none?
        clear_chat_lua_script_selection
        @chat_context_preparation = nil
        @chat_navigation_preparation = nil
        retire_chat_navigation_turn
        @chat_context_mode = mode
        @chat_panel.not_nil!.context_label = "None"
        @status_log.info("Chat context set to None for the next accepted send")
        return
      end
      if reason = chat_context_unavailable_reason(mode)
        @status_log.warning(reason)
        return
      end
      if mode.project_navigation?
        unless preparation = capture_chat_navigation_preparation
          @status_log.warning("Project root changed; choose Chat context again")
          return
        end
        clear_chat_lua_script_selection
        @chat_context_preparation = nil
        @chat_navigation_preparation = preparation
        retire_chat_navigation_turn
        @chat_context_mode = mode
        @chat_panel.not_nil!.context_label = chat_context_header_label(mode)
        @status_log.info("Chat context set to #{chat_context_header_label(mode)} for the next accepted send")
        return
      end
      unless preparation = capture_chat_context_preparation(mode, include_lua_grant: false)
        @status_log.warning("Editor context changed; choose Chat context again")
        return
      end
      clear_chat_lua_script_selection
      @chat_navigation_preparation = nil
      retire_chat_navigation_turn
      @chat_context_preparation = preparation
      @chat_context_mode = mode
      @chat_panel.not_nil!.context_label = chat_context_header_label(mode)
      @status_log.info("Chat context set to #{chat_context_header_label(mode)} for the next accepted send")
    end

    private def chat_lua_context_shortcut_unavailable_reason(mode : Chat::ContextMode) : String?
      return "Chat Lua requires an external Chat provider" unless chat_external_transport?
      if reason = chat_context_unavailable_reason(mode)
        return reason
      end
      return "Wait for the current Chat request to finish before selecting a Lua script" if @chat_frontend.try(&.active?)
      return "Cancel the active local Lua script before selecting Chat Lua" if lua_script_active?
      return "Close the local Lua review before selecting Chat Lua" if lua_script_review_active?
      return "A Lua worker is already active" if lua_execution_busy?
      nil
    rescue
      "Chat Lua context shortcut is unavailable"
    end

    private def chat_context_header_label(mode : Chat::ContextMode) : String
      case mode
      when .none?                    then "None"
      when .project_navigation?      then "Project navigation"
      when .project_navigation_read? then "Project navigation + read"
      when .selection?               then "Selection"
      when .selection_proposals?     then "Selection + Propose"
      when .active_buffer?           then "Buffer"
      when .buffer_proposals?        then "Whole-file proposals"
      when .buffer_tools?            then "Read tools"
      else                                "Tools"
      end
    end

    private def chat_context_unavailable_reason(mode : Chat::ContextMode) : String?
      return nil if mode.none?
      if mode.project_navigation?
        editor_tools_current_context
        return nil
      end
      buffer = active_buffer_internal
      editor = active_editor_internal
      return "No active editor" unless buffer && editor
      return "Active editor is not a file in the project" unless editor_tools_file_context_for(buffer.not_nil!)
      editing = editor.not_nil!.as?(EditingTextEditor)
      return "Active editor context is unavailable" unless editing
      if mode.selection? || mode.selection_proposals?
        bytes = editing.not_nil!.chat_selection_byte_length(Chat::MAX_CONTEXT_BYTES)
        return "No non-empty editor selection" unless bytes
        return "Selection exceeds the 16 KiB context limit" if bytes.not_nil! > Chat::MAX_CONTEXT_BYTES
        return "Selection is empty" if bytes.not_nil! == 0
      elsif mode.active_buffer? && editing.not_nil!.search_byte_length > Chat::MAX_CONTEXT_BYTES
        return "Active buffer exceeds the 16 KiB context limit; choose Buffer read tools"
      end
      nil
    rescue
      mode.project_navigation? ? "Project root is unavailable" : "Active editor context is unavailable"
    end

    private def capture_chat_navigation_preparation : ChatNavigationPreparation?
      tool_context = editor_tools_current_context
      context = Chat::SubmissionContext.new(Chat::ContextMode::ProjectNavigation,
        "Project navigation")
      ChatNavigationPreparation.new(context, tool_context, chat_root_identity(tool_context))
    rescue
      nil
    end

    private def chat_navigation_preparation_current?(preparation : ChatNavigationPreparation) : Bool
      return false if preparation.stale
      current = editor_tools_current_context
      current == preparation.tool_context && chat_root_identity(current) == preparation.root_identity
    rescue
      false
    end

    private def editor_tools_file_context_for(buffer : OpenBuffer) : EditorTools::Context?
      context = editor_tools_current_context
      canonical_editor_tool_file(buffer.path, context) ? context : nil
    rescue
      nil
    end

    private def capture_chat_context_preparation(
      mode : Chat::ContextMode,
      include_lua_grant : Bool = true,
    ) : ChatContextPreparation?
      snapshot = capture_chat_snapshot(mode, include_lua_grant)
      return unless snapshot
      source = snapshot.not_nil!
      buffer = source[:buffer]
      editor = source[:editor].try(&.as?(EditingTextEditor))
      reference = source[:reference]
      tool_context = source[:tool_context]
      return unless buffer && editor && reference && tool_context
      return if editor.not_nil!.chat_selection_epoch_exhausted? &&
                (mode.selection? || mode.selection_proposals?)
      relative_path = source[:context].source_path
      return unless relative_path
      ChatContextPreparation.new(
        source[:context],
        tool_context.not_nil!,
        buffer.not_nil!,
        editor.not_nil!,
        reference.not_nil!,
        reference.not_nil!.id,
        reference.not_nil!.revision,
        source[:coordinates],
        source[:selection_epoch],
        buffer.not_nil!.version,
        relative_path.not_nil!,
        chat_root_identity(tool_context),
        @chat_edit_view_epoch,
        active_editor_tabs,
        @active_editor_group,
        editor.not_nil!.modified?
      )
    rescue
      nil
    end

    private def capture_chat_snapshot(mode : Chat::ContextMode,
                                      include_lua_grant : Bool = true) : NamedTuple(
      context: Chat::SubmissionContext,
      tool_context: EditorTools::Context?,
      buffer: OpenBuffer?,
      editor: Tui::TextEditor?,
      reference: EditorToolsController::BufferReference?,
      coordinates: Tuple(Int32, Int32, Int32, Int32)?,
      selection_epoch: UInt64?,
    )?
      unless mode.none?
        buffer = active_buffer_internal
        editor = active_editor_internal
        return unless buffer && editor
        tool_context = editor_tools_file_context_for(buffer.not_nil!)
        return unless tool_context
        return unless canonical_editor_tool_file(buffer.not_nil!.path, tool_context.not_nil!)
        editing = editor.not_nil!.as?(EditingTextEditor)
        return unless editing
        reference = editor_tool_buffer_reference(buffer.not_nil!)
        reference.refresh_revision!
        coordinates = editing.not_nil!.chat_selection_coordinates
        source_range = coordinates.try do |value|
          Chat::SourceRange.new(value[0] + 1, value[1], value[2] + 1, value[3])
        end
        selection_epoch = if mode.selection? || mode.selection_proposals?
                            return if editing.not_nil!.chat_selection_epoch_exhausted?
                            editing.not_nil!.chat_selection_epoch
                          end
        canonical = canonical_editor_tool_file(buffer.not_nil!.path, tool_context.not_nil!)
        source_path = canonical.try { |path| editor_tools_relative_path(path, tool_context.not_nil!) }
        return unless source_path
        text = case mode
               when .selection?, .selection_proposals?
                 value = editing.not_nil!.chat_selection_snapshot(Chat::MAX_CONTEXT_BYTES)
                 return unless value && !value.not_nil!.empty?
                 value.not_nil!
               when .active_buffer?
                 return if editing.not_nil!.search_byte_length > Chat::MAX_CONTEXT_BYTES
                 editing.not_nil!.text
               when .buffer_tools?
                 ""
               when .buffer_proposals?
                 ""
               when .project_navigation_read?
                 ""
               else
                 return
               end
        label = case mode
                when .selection?               then "Selection"
                when .selection_proposals?     then "Selection proposals (read + propose)"
                when .active_buffer?           then "Active buffer"
                when .buffer_proposals?        then "Whole-file proposals"
                when .project_navigation_read? then "Project navigation + exact-buffer read"
                else                                "Buffer read tools"
                end
        snapshot = Chat::SubmissionContext.new(mode, label, text,
          reference.id, reference.revision, include_lua_grant ? chat_lua_grant(mode) : nil,
          source_path: source_path.not_nil!, source_range: source_range)
        return {
          context:         snapshot,
          tool_context:    tool_context,
          buffer:          buffer,
          editor:          editor,
          reference:       reference,
          coordinates:     coordinates,
          selection_epoch: selection_epoch,
        }
      end

      tool_context = editor_tools_current_context
      {
        context:         Chat::SubmissionContext.none,
        tool_context:    tool_context,
        buffer:          nil,
        editor:          nil,
        reference:       nil,
        coordinates:     nil,
        selection_epoch: nil,
      }
    rescue
      nil
    end

    private def open_chat_settings : Nil
      return if close_confirmation_active? || external_review_active? || recovery_review_active?
      close_command_palette
      close_context_menu
      close_lsp_popup
      close_quick_open
      close_problems
      close_git_view
      close_settings_dialog if @settings.open
      close_search_panel if @search.open
      @clipboard_paste_generation &+= 1_u64

      config = @chat_provider_config
      safe_config = JSON.parse(config.to_json).as_h
      enabled = config.validation_error.nil? && safe_config["enabled"].as_bool
      endpoint = safe_config["endpoint"].as_s
      model = safe_config["model"].as_s
      key_env = safe_config["key_env"].as_s
      tokens = safe_config["max_completion_tokens"].as_i
      reasoning_effort = safe_config["reasoning_effort"]?.try(&.as_s?) || ""
      @chat_settings_fields = [
        EditableInput.new(enabled.to_s, 5),
        EditableInput.new(endpoint, 2048),
        EditableInput.new(model, 256),
        EditableInput.new(key_env, 128),
        EditableInput.new(tokens.to_s, 5),
        EditableInput.new(reasoning_effort, 16),
      ] of EditableInput
      @chat_settings_index = 0
      @chat_settings_error = if config.validation_error
                               "Saved provider values were invalid; Chat stays disabled until reviewed."
                             else
                               nil
                             end
      @chat_settings_open = true
      enter_input_mode(CHAT_SETTINGS_MODE)
      @chat_settings_overlay = open_overlay(@chat_settings_overlay, ->(buffer : Tui::Buffer, clip : Tui::Rect) {
        render_chat_settings(buffer, clip)
      })
      mark_dirty!
    end

    private def chat_settings_active? : Bool
      @chat_settings_open && active_input_mode == CHAT_SETTINGS_MODE
    end

    private def chat_review_active? : Bool
      !@chat_review_capture.nil? && active_input_mode == CHAT_REVIEW_MODE
    end

    private def close_chat_settings : Nil
      return unless @chat_settings_open
      close_overlay(@chat_settings_overlay)
      @chat_settings_overlay = nil
      @chat_settings_open = false
      @chat_settings_fields.clear
      @chat_settings_error = nil
      exit_input_mode(CHAT_SETTINGS_MODE)
      mark_dirty!
    end

    private def handle_chat_settings_input(event : Tui::KeyEvent) : Bool
      if event.matches?("escape") || event.matches?("esc")
        close_chat_settings
      elsif !chat_settings_geometry_available?
        mark_dirty!
      elsif event.matches?("ctrl+s")
        save_chat_settings
      elsif event.matches?("shift+tab")
        @chat_settings_index = (@chat_settings_index - 1) % @chat_settings_fields.size
        mark_dirty!
      elsif event.matches?("up")
        @chat_settings_index = (@chat_settings_index - 1) % @chat_settings_fields.size
        mark_dirty!
      elsif event.matches?("down") || event.matches?("tab")
        @chat_settings_index = (@chat_settings_index + 1) % @chat_settings_fields.size
        mark_dirty!
      else
        field = @chat_settings_fields[@chat_settings_index]?
        if field
          if @chat_settings_index == 0 && event.matches?("space")
            field.not_nil!.value = if field.not_nil!.value == "true"
                                     "false"
                                   else
                                     "true"
                                   end
            @chat_settings_error = nil
            mark_dirty!
          else
            handle_editable_input_key(field.not_nil!, event, -> { @chat_settings_error = nil; mark_dirty! },
              -> { @chat_settings_error = "Field limit reached" })
          end
        end
      end
      true
    end

    private def handle_chat_settings_paste(text : String) : Bool
      unless chat_settings_geometry_available?
        mark_dirty!
        return true
      end
      field = @chat_settings_fields[@chat_settings_index]?
      if field
        handle_editable_input_paste(field.not_nil!, text, -> { @chat_settings_error = nil; mark_dirty! },
          -> { @chat_settings_error = "Field limit reached" })
      end
      true
    end

    private def save_chat_settings : Nil
      return if @chat_settings_fields.size != 6
      unless chat_settings_geometry_available?
        mark_dirty!
        return
      end
      enabled_text = @chat_settings_fields[0].value
      unless enabled_text == "true" || enabled_text == "false"
        @chat_settings_error = "Enabled must be true or false"
        mark_dirty!
        return
      end
      token_value = @chat_settings_fields[4].value.to_i?
      unless token_value
        @chat_settings_error = "Output-token limit must be an integer from 1 to 32768"
        mark_dirty!
        return
      end
      config = Chat::ProviderConfig.new(
        enabled: enabled_text == "true",
        endpoint: @chat_settings_fields[1].value,
        model: @chat_settings_fields[2].value,
        key_env: @chat_settings_fields[3].value,
        max_completion_tokens: token_value.not_nil!,
        reasoning_effort: @chat_settings_fields[5].value.empty? ? nil : @chat_settings_fields[5].value
      )
      if message = config.validation_error
        @chat_settings_error = message
        mark_dirty!
        return
      end
      path = @keymap_path
      unless path && !path.not_nil!.empty?
        @chat_settings_error = "No settings file is available to save Chat provider settings"
        mark_dirty!
        return
      end
      begin
        SettingsConfig.save_chat(path.not_nil!, config)
      rescue
        @chat_settings_error = "Chat provider settings could not be saved"
        mark_dirty!
        return
      end
      chat_provider_transport_changed(config)
      close_chat_settings
    end

    private def open_chat_send_review : Bool
      return false unless chat_external_transport?
      return true if @chat_review_capture
      unless capture = build_chat_review_capture
        preparation = @chat_context_preparation
        navigation = @chat_navigation_preparation
        reason = if navigation && (navigation.not_nil!.stale || !chat_navigation_preparation_current?(navigation.not_nil!))
                   "Project root changed; choose Chat context again."
                 elsif preparation.try(&.stale)
                   "Chat context is stale; choose Chat context again."
                 else
                   @chat_frontend.try(&.review_unavailable_reason) ||
                     chat_context_unavailable_reason(@chat_context_mode) ||
                     "Editor context changed; choose Chat context again or select None."
                 end
        @status_log.warning(reason)
        mark_dirty!
        return false
      end
      @chat_review_capture = capture
      @chat_review_scroll = 0
      @chat_review_lines = chat_review_content_lines(capture, [@rect.width - 12, 20].max)
      @clipboard_paste_generation &+= 1_u64
      enter_input_mode(CHAT_REVIEW_MODE)
      @chat_review_overlay = open_overlay(@chat_review_overlay, ->(buffer : Tui::Buffer, clip : Tui::Rect) {
        render_chat_send_review(buffer, clip)
      })
      mark_dirty!
      true
    end

    private def build_chat_review_capture : ChatUiReviewCapture?
      panel = @chat_panel
      frontend = @chat_frontend
      return unless panel && frontend && frontend.external?
      preparation = @chat_context_preparation
      navigation = @chat_navigation_preparation
      snapshot = if navigation
                   frozen = navigation.not_nil!
                   unless chat_navigation_preparation_current?(frozen)
                     frozen.mark_stale
                     return
                   end
                   {
                     context:         frozen.context,
                     tool_context:    frozen.tool_context,
                     buffer:          nil,
                     editor:          nil,
                     reference:       nil,
                     coordinates:     nil,
                     selection_epoch: nil,
                   }
                 elsif preparation
                   frozen = preparation.not_nil!
                   unless chat_context_preparation_current?(frozen)
                     frozen.mark_stale
                     return
                   end
                   {
                     context:         frozen.context,
                     tool_context:    frozen.tool_context,
                     buffer:          frozen.buffer,
                     editor:          frozen.editor,
                     reference:       frozen.reference,
                     coordinates:     frozen.coordinates,
                     selection_epoch: frozen.selection_epoch,
                   }
                 elsif @chat_context_mode.none?
                   capture_chat_snapshot(Chat::ContextMode::None)
                 else
                   # Explicit file contexts must have an action-time receipt.
                   # Never repair a missing fence by retargeting current input.
                   nil
                 end
      return unless snapshot
      request = frontend.review_request(snapshot.not_nil![:context])
      return unless request
      composer = panel.not_nil!.composer
      approval = Chat::SubmissionReview.new(
        request.not_nil!,
        @chat_provider_revision,
        chat_root_identity(snapshot.not_nil![:tool_context]),
        composer.mutation_revision
      )
      source_buffer = snapshot.not_nil![:buffer]
      source_editor = snapshot.not_nil![:editor]
      source_selection_epoch = snapshot.not_nil![:selection_epoch]
      tool_context = snapshot.not_nil![:tool_context]
      source_relative_path = if navigation
                               nil
                             elsif preparation
                               preparation.not_nil!.relative_path
                             elsif source_buffer && tool_context
                               canonical = canonical_editor_tool_file(source_buffer.not_nil!.path, tool_context.not_nil!)
                               canonical.try { |path| editor_tools_relative_path(path, tool_context.not_nil!) }
                             else
                               nil
                             end
      return if !request.not_nil!.context.mode.none? && !request.not_nil!.context.mode.project_navigation? && source_relative_path.nil?
      return if !request.not_nil!.context.mode.none? && !request.not_nil!.context.mode.project_navigation? &&
                request.not_nil!.context.source_path != source_relative_path
      source_reference = snapshot.not_nil![:reference]
      source_reference_id = preparation.try(&.reference_id) || source_reference.try(&.id)
      source_reference_revision = preparation.try(&.reference_revision) || source_reference.try(&.revision)
      ChatUiReviewCapture.new(
        approval,
        @chat_provider_config.to_json,
        frontend.lifetime_revision,
        composer,
        composer.text,
        composer.mutation_revision,
        {composer.cursor_line, composer.cursor_col},
        composer.chat_selection_coordinates,
        source_buffer,
        source_editor,
        source_buffer.try(&.version),
        snapshot.not_nil![:reference],
        snapshot.not_nil![:coordinates],
        source_selection_epoch,
        source_relative_path,
        preparation.try(&.view_epoch) || 0_u64,
        preparation.try(&.editor_group) || active_editor_tabs,
        preparation.try(&.group) || @active_editor_group,
        source_reference_id,
        source_reference_revision,
        source_editor.try(&.modified?),
        request.not_nil!.context.mode.navigation_context? ? nil : chat_lua_selected_entry,
        request.not_nil!.context.mode.navigation_context? ? nil : chat_lua_selected_entry.try(&.source)
      )
    rescue
      nil
    end

    private def chat_context_preparation_current?(preparation : ChatContextPreparation) : Bool
      return false if preparation.stale
      return false unless @chat_edit_view_epoch == preparation.view_epoch
      return false unless @active_editor_group == preparation.group
      return false unless active_editor_tabs.same?(preparation.editor_group)
      return false unless active_buffer_internal.try(&.same?(preparation.buffer))
      return false unless active_editor_internal.try(&.same?(preparation.editor))
      return false unless preparation.buffer.version == preparation.buffer_version
      return false if preparation.buffer.version == Int32::MAX
      return false unless preparation.buffer.views.any? { |view| view.same?(preparation.editor) }
      return false unless preparation.editor.document.same?(preparation.buffer.editor.document)
      return false unless @document_session.open_buffers[preparation.buffer.path.to_s]?.try(&.same?(preparation.buffer))
      return false unless preparation.editor.modified? == preparation.modified

      current_root = editor_tools_current_context
      return false unless current_root == preparation.tool_context
      return false unless chat_root_identity(current_root) == preparation.root_identity
      canonical = canonical_editor_tool_file(preparation.buffer.path, current_root)
      relative = canonical.try { |path| editor_tools_relative_path(path, current_root) }
      return false unless relative == preparation.relative_path

      reference = editor_tool_buffer_reference(preparation.buffer)
      return false unless reference.same?(preparation.reference)
      reference.refresh_revision!
      return false unless reference.id == preparation.reference_id
      return false unless reference.revision == preparation.reference_revision
      return false unless preparation.context.buffer_id == preparation.reference_id
      return false unless preparation.context.revision == preparation.reference_revision

      if preparation.context.mode.selection? || preparation.context.mode.selection_proposals?
        return false if preparation.editor.chat_selection_epoch_exhausted?
        return false unless preparation.editor.chat_selection_epoch == preparation.selection_epoch
        coordinates = preparation.editor.chat_selection_coordinates
        return false unless coordinates == preparation.coordinates
        current_range = coordinates.try do |value|
          Chat::SourceRange.new(value[0] + 1, value[1], value[2] + 1, value[3])
        end
        return false unless current_range == preparation.context.source_range
      end
      true
    rescue
      false
    end

    private def chat_root_identity(context : EditorTools::Context?) : String
      return "unavailable" unless context
      "#{context.not_nil!.project_root}\0#{context.not_nil!.epoch}"
    end

    private def handle_chat_review_input(event : Tui::KeyEvent) : Bool
      if event.matches?("y")
        if chat_review_approvable?
          approve_chat_send_review
        else
          mark_dirty!
        end
      elsif event.matches?("escape") || event.matches?("esc") || event.matches?("enter") || event.matches?("return")
        close_chat_send_review
      elsif event.matches?("up")
        @chat_review_scroll = Math.max(@chat_review_scroll - 1, 0)
        mark_dirty!
      elsif event.matches?("down")
        @chat_review_scroll += 1
        mark_dirty!
      elsif event.matches?("pageup")
        @chat_review_scroll = Math.max(@chat_review_scroll - [@rect.height - 6, 1].max, 0)
        mark_dirty!
      elsif event.matches?("pagedown")
        @chat_review_scroll += [@rect.height - 6, 1].max
        mark_dirty!
      end
      true
    end

    private def approve_chat_send_review : Nil
      previous = @chat_review_capture
      return close_chat_send_review unless previous
      current = build_chat_review_capture
      unless current && chat_review_capture_matches?(previous.not_nil!, current.not_nil!)
        close_chat_send_review
        @status_log.warning("Chat send review is stale; prompt retained")
        mark_dirty!
        return
      end
      request = previous.not_nil!.approval.request
      context = request.context
      if context.mode.navigation_context?
        @chat_approved_navigation = ChatNavigationApproval.new(
          context,
          previous.not_nil!.approval.root_identity,
          @chat_provider_revision,
          previous.not_nil!.lifetime_revision,
          previous.not_nil!.source_buffer,
          previous.not_nil!.source_reference,
          previous.not_nil!.source_version,
          previous.not_nil!.source_relative_path
        )
      elsif context.mode.tool_context?
        @chat_approved_tool_context = context
        @chat_approved_tool_root_identity = previous.not_nil!.approval.root_identity
        @chat_approved_selection_epoch = previous.not_nil!.source_selection_epoch
      end
      submitted = false
      begin
        retire_chat_navigation_turn
        chat_edit_turn_started
        chat_lua_turn_started(context, previous.not_nil!.lua_entry)
        submitted = @chat_frontend.not_nil!.submit(context)
      ensure
        @chat_approved_tool_context = nil
        @chat_approved_tool_root_identity = nil
        @chat_approved_selection_epoch = nil
        @chat_approved_navigation = nil
      end
      close_chat_send_review
      if submitted
        @chat_lua_selected_entry = nil
        @chat_context_preparation = nil
        @chat_navigation_preparation = nil
        @chat_context_mode = Chat::ContextMode::None
        @chat_panel.not_nil!.context_label = "None"
      else
        chat_lua_turn_finished
        @status_log.warning("Chat provider could not start the approved request; draft retained")
      end
      @chat_panel.not_nil!.sync_from_frontend
      mark_dirty!
    end

    private def chat_review_capture_matches?(captured : ChatUiReviewCapture,
                                             current : ChatUiReviewCapture) : Bool
      a = captured.approval
      b = current.approval
      return false unless a.matches?(b.request, @chat_provider_revision,
                            b.root_identity, current.composer_revision)
      return false unless captured.provider_json == current.provider_json
      return false unless captured.lifetime_revision == current.lifetime_revision
      return false unless captured.composer.same?(current.composer)
      return false unless captured.composer_text == current.composer_text
      return false unless captured.composer_revision == current.composer_revision
      return false unless captured.composer_cursor == current.composer_cursor
      return false unless captured.composer_selection == current.composer_selection
      return false unless same_optional_object?(captured.source_buffer, current.source_buffer)
      return false unless same_optional_object?(captured.source_editor, current.source_editor)
      if captured.source_buffer
        return false unless captured.view_epoch == current.view_epoch
        return false unless captured.group == current.group
        return false unless captured.editor_group.same?(current.editor_group)
      end
      return false unless captured.source_version == current.source_version
      return false unless captured.source_relative_path == current.source_relative_path
      return false unless captured.source_modified == current.source_modified
      return false unless captured.source_coordinates == current.source_coordinates
      return false unless captured.source_selection_epoch == current.source_selection_epoch
      return false unless same_optional_object?(captured.lua_entry, current.lua_entry)
      return false unless captured.lua_source == current.lua_source
      captured_ref = captured.source_reference
      current_ref = current.source_reference
      return false unless same_optional_object?(captured_ref, current_ref)
      return false unless captured.source_reference_id == current.source_reference_id
      return false unless captured.source_reference_revision == current.source_reference_revision
      if captured_ref && current_ref
        return false unless captured.source_reference_id == captured_ref.not_nil!.id
        return false unless captured.source_reference_revision == captured_ref.not_nil!.revision
        return false unless current.source_reference_id == current_ref.not_nil!.id
        return false unless current.source_reference_revision == current_ref.not_nil!.revision
      end
      true
    end

    private def same_optional_object?(left : T?, right : T?) : Bool forall T
      if left && right
        left.not_nil!.same?(right.not_nil!)
      else
        left.nil? && right.nil?
      end
    end

    private def close_chat_send_review : Nil
      close_overlay(@chat_review_overlay)
      @chat_review_overlay = nil
      @chat_review_capture = nil
      @chat_review_lines.clear
      @chat_review_scroll = 0
      exit_input_mode(CHAT_REVIEW_MODE)
      @clipboard_paste_generation &+= 1_u64
      mark_dirty!
    end

    private def chat_review_approvable? : Bool
      if @chat_review_capture.try(&.lua_entry)
        @rect.width >= 72 && @rect.height >= 14
      else
        @rect.width >= 36 && @rect.height >= 8
      end
    end

    private def chat_context_session(context : Chat::SubmissionContext) : EditorTools::Session
      return chat_navigation_context_session(context) if context.mode.navigation_context?

      approved = @chat_approved_tool_context
      raise "read-buffer scope is not approved" unless approved && approved.not_nil! == context
      owner_context = editor_tools_current_context
      approved_root = @chat_approved_tool_root_identity
      raise "selected-buffer root is not approved" unless approved_root && chat_root_identity(owner_context) == approved_root
      raise "selected-buffer context is unavailable" unless context.mode.tool_context?
      receipt = chat_edit_capture_turn(context)
      @chat_edit_turn_receipt = receipt
      @chat_lua_turn_receipt = receipt

      source = resolve_editor_tool_buffer(context.buffer_id.not_nil!, owner_context)
      source.refresh_revision!
      unless source.id == context.buffer_id && source.revision == context.revision
        raise "approved buffer revision changed"
      end
      grant = context.lua_script_grant
      if entry = chat_lua_turn_entry
        raise "approved Chat Lua grant is unavailable" unless grant
        unless grant.not_nil!.id == entry.not_nil!.id && grant.not_nil!.name == entry.not_nil!.name &&
               grant.not_nil!.digest == entry.not_nil!.digest &&
               grant.not_nil!.effective_capabilities == chat_lua_effective_capabilities(entry.not_nil!, context.mode)
          raise "approved Chat Lua grant changed"
        end
      elsif grant
        raise "Chat Lua grant has no frozen host entry"
      end

      capabilities = [EditorTools::Capability::ReadEditor]
      capabilities << EditorTools::Capability::ProposeEdits if context.mode.proposal_context?
      capabilities << EditorTools::Capability::RunScript if grant
      backend = EditorToolsController::Backend.new(
        -> { chat_scoped_context(context, receipt) },
        ->(request : EditorTools::Request, permit : EditorTools::ExecutionPermit) {
          execute_chat_scoped_tool(context, receipt, request, permit)
        }
      )
      EditorTools::Host.new(backend,
        EditorTools::Limits.new(max_calls: Chat::MAX_TOOL_ATTEMPTS)).open_session(
        EditorTools::Consumer::Chat, capabilities
      )
    end

    private def chat_scoped_context(context : Chat::SubmissionContext,
                                    receipt : ChatEditProposalReceipt) : EditorTools::Context
      frontend = @chat_frontend
      submission_live = frontend.try(&.active?) == true ||
                        frontend.try(&.constructing_context_session?(context)) == true
      if submission_live &&
         @chat_lua_turn_context.try(&.== context) == true &&
         @chat_lua_turn_receipt.try(&.same?(receipt)) == true &&
         @chat_edit_turn_receipt.try(&.same?(receipt)) == true &&
         chat_edit_receipt_current?(receipt, check_frontend_state: false)
        receipt.context
      else
        EditorTools::Context.new(receipt.context.project_root,
          "chat-revoked-#{receipt.proposal_revision}")
      end
    rescue
      EditorTools::Context.new(receipt.context.project_root,
        "chat-revoked-#{receipt.proposal_revision}")
    end

    private def execute_chat_scoped_tool(context : Chat::SubmissionContext,
                                         receipt : ChatEditProposalReceipt,
                                         request : EditorTools::Request,
                                         permit : EditorTools::ExecutionPermit) : JSON::Any
      require_editor_tools_permit!(permit)
      unless @chat_lua_turn_context.try(&.== context) == true &&
             @chat_lua_turn_receipt.try(&.same?(receipt)) == true &&
             @chat_frontend.try(&.active?) == true &&
             chat_edit_receipt_current?(receipt, check_frontend_state: false)
        raise EditorTools::Failure.new(EditorTools::Status::Stale, "approved Chat buffer receipt is stale")
      end
      if chat_lua_turn_entry && chat_lua_child_failed? && request.is_a?(EditorTools::ProposeEditsRequest)
        raise EditorTools::Failure.new(EditorTools::Status::Denied,
          "proposal is unavailable after the named-script child failed")
      end
      result = case request
               when EditorTools::ReadBufferRequest
                 unless request.buffer_id == receipt.buffer_id && request.revision == receipt.revision
                   raise EditorTools::Failure.new(EditorTools::Status::Denied, "read is outside the approved buffer revision")
                 end
                 editor_tools_read_buffer(request, permit,
                   context.mode.selection_proposals? ? receipt.source_range.try(&.to_editor_coordinates) : nil)
               when EditorTools::ProposeEditsRequest
                 unless context.mode.proposal_context? && request.buffer_id == receipt.buffer_id &&
                        request.revision == receipt.revision
                   raise EditorTools::Failure.new(EditorTools::Status::Denied, "proposal is outside the approved buffer revision and mode")
                 end
                 chat_edit_prepare_proposal(request, permit)
               else
                 raise EditorTools::Failure.new(EditorTools::Status::Denied,
                   "Chat only supports exact selected-buffer reads and reviewed proposals")
               end
      require_editor_tools_permit!(permit)
      unless chat_edit_receipt_current?(receipt, check_frontend_state: false)
        raise EditorTools::Failure.new(EditorTools::Status::Stale, "approved Chat buffer receipt changed")
      end
      result
    end

    private def render_chat_settings(buffer : Tui::Buffer, clip : Tui::Rect) : Nil
      width = chat_settings_modal_width
      height = chat_settings_modal_height
      unless chat_settings_geometry_available?
        draw_text_line(buffer, clip, @rect.x, @rect.y, "Chat Provider Settings", Tui::Style.new(fg: Theme::Popup.title), @rect.width)
        draw_text_line(buffer, clip, @rect.x, @rect.y + 1, chat_settings_resize_notice, Tui::Style.new(fg: Theme::Popup.text), @rect.width) if @rect.height > 1
        return
      end
      x = @rect.x + (@rect.width - width) // 2
      y = @rect.y + (@rect.height - height) // 2
      modal_clip = clip.intersect(Tui::Rect.new(x, y, width, height))
      return unless modal_clip
      bg = Tui::Style.new(fg: Theme::Popup.text, bg: Theme::Popup.active_bg)
      border = Tui::Style.new(fg: Theme::Popup.border, bg: Theme::Popup.active_bg)
      title = Tui::Style.new(fg: Theme::Popup.title, bg: Theme::Popup.active_bg, attrs: Tui::Attributes::Bold)
      active = Tui::Style.new(fg: Theme::Popup.active_fg, bg: Theme::Popup.active_bg, attrs: Tui::Attributes::Bold)
      error = Tui::Style.new(fg: Theme::Status.error, bg: Theme::Popup.active_bg)
      draw_box_border(buffer, modal_clip.not_nil!, x, y, width, height, border, bg, "Chat Provider Settings", title)
      @chat_settings_fields.each_with_index do |field, index|
        row = y + 1 + index
        next if row >= y + height - 2
        label = "#{CHAT_SETTINGS_FIELD_LABELS[index]}:"
        draw_text_line(buffer, modal_clip.not_nil!, x + 2, row, label,
          index == @chat_settings_index ? active : bg, [label.size + 1, width - 5].min)
        value_x = x + 2 + Tui::Unicode.display_width(label) + 1
        value_width = width - (value_x - x) - 2
        if value_width > 0
          if index == @chat_settings_index
            cursor = Tui::Style.new(fg: Theme::Popup.active_bg, bg: Theme::Popup.title,
              attrs: Tui::Attributes::Bold)
            EditableInputRenderer.render(buffer, Tui::Rect.new(value_x, row, value_width, 1),
              chat_safe_editable_input(field), active, bg, cursor, modal_clip.not_nil!)
          else
            shown = field.value.empty? ? "<blank>" : chat_safe_display(field.value)
            draw_text_line(buffer, modal_clip.not_nil!, value_x, row, shown, bg, value_width)
          end
        end
      end
      message = @chat_settings_error || "Space toggle enabled | Ctrl+S save | Esc cancel"
      draw_text_line(buffer, modal_clip.not_nil!, x + 2, y + height - 2,
        message, @chat_settings_error ? error : bg, width - 4)
    end

    private def chat_settings_modal_width : Int32
      [@rect.width - 4, 84].min
    end

    private def chat_settings_modal_height : Int32
      [10, @rect.height - 2].min
    end

    private def chat_settings_minimum_modal_width : Int32
      reasoning_label = "#{CHAT_SETTINGS_FIELD_LABELS.last}:"
      longest_effort = Chat::ProviderConfig::REASONING_EFFORTS.max_of(&.size)
      # Keep one additional cell for the caret when the longest value is active.
      6 + Tui::Unicode.display_width(reasoning_label) + longest_effort
    end

    private def chat_settings_minimum_modal_height : Int32
      CHAT_SETTINGS_FIELD_LABELS.size + 3
    end

    private def chat_settings_geometry_available? : Bool
      chat_settings_modal_width >= chat_settings_minimum_modal_width &&
        chat_settings_modal_height >= chat_settings_minimum_modal_height
    end

    private def chat_settings_resize_notice : String
      "Resize to show all fields | Esc cancel"
    end

    private def render_chat_send_review(buffer : Tui::Buffer, clip : Tui::Rect) : Nil
      capture = @chat_review_capture
      return unless capture
      unless chat_review_approvable?
        draw_text_line(buffer, clip, @rect.x, @rect.y, "Review Chat send", Tui::Style.new(fg: Theme::Popup.title), @rect.width)
        draw_text_line(buffer, clip, @rect.x, @rect.y + 1, "Resize to review | Enter/Esc cancel", Tui::Style.new(fg: Theme::Popup.text), @rect.width) if @rect.height > 1
        return
      end
      width = [@rect.width - 2, 96].min
      height = [@rect.height, 24].min
      if width < 8 || height < 4
        draw_text_line(buffer, clip, @rect.x, @rect.y, "Review Chat send", Tui::Style.new(fg: Theme::Popup.title), @rect.width)
        draw_text_line(buffer, clip, @rect.x, @rect.y + 1, "Resize to review | Enter/Esc cancel", Tui::Style.new(fg: Theme::Popup.text), @rect.width) if @rect.height > 1
        return
      end
      x = @rect.x + (@rect.width - width) // 2
      y = @rect.y + (@rect.height - height) // 2
      modal_clip = clip.intersect(Tui::Rect.new(x, y, width, height))
      return unless modal_clip
      bg = Tui::Style.new(fg: Theme::Popup.text, bg: Theme::Popup.active_bg)
      border = Tui::Style.new(fg: Theme::Popup.border, bg: Theme::Popup.active_bg)
      title = Tui::Style.new(fg: Theme::Popup.title, bg: Theme::Popup.active_bg, attrs: Tui::Attributes::Bold)
      muted = Tui::Style.new(fg: Theme::Status.timestamp, bg: Theme::Popup.active_bg)
      active = Tui::Style.new(fg: Theme::Popup.active_fg, bg: Theme::Popup.active_bg, attrs: Tui::Attributes::Bold)
      draw_box_border(buffer, modal_clip.not_nil!, x, y, width, height, border, bg, "Review Chat send", title)
      content_width = width - 4
      @chat_review_lines = chat_review_content_lines(capture.not_nil!, content_width)
      visible = height - 4
      max_scroll = [@chat_review_lines.size - visible, 0].max
      @chat_review_scroll = @chat_review_scroll.clamp(0, max_scroll)
      visible.times do |index|
        line = @chat_review_lines[@chat_review_scroll + index]?
        break unless line
        draw_text_line(buffer, modal_clip.not_nil!, x + 2, y + 1 + index,
          line.not_nil!, index == 0 ? active : bg, content_width)
      end
      draw_text_line(buffer, modal_clip.not_nil!, x + 2, y + height - 2,
        "#{chat_review_approvable? ? "Y send" : "Resize to review"} | Enter/Esc cancel | Up/Down scroll", muted, content_width)
    end

    private def chat_review_content_lines(capture : ChatUiReviewCapture, width : Int32) : Array(String)
      request = capture.approval.request
      context = request.context
      config = Chat::ProviderConfig.from_json(JSON.parse(capture.provider_json))
      lines = [] of String
      append_chat_review_text(lines, "Send this prompt and visible history to #{config.model}", width)
      append_chat_review_text(lines, "Destination: #{config.endpoint}", width)
      credential = if config.key_env.empty? && (config.endpoint.starts_with?("http://127.0.0.1") || config.endpoint.starts_with?("http://[::1]"))
                     "Credential: none (loopback)"
                   else
                     "Credential: environment variable #{config.key_env} (value not shown)"
                   end
      append_chat_review_text(lines, credential, width)
      append_chat_review_text(lines, "Output limit: #{config.max_completion_tokens} tokens/request; at most 4 requests/turn", width)
      append_chat_review_text(lines, "Reasoning effort: #{config.reasoning_effort || "provider default"}", width)
      append_chat_review_text(lines, "History: #{request.history.size} previous messages, #{request.history_bytes} bytes (shown below)", width)
      case context.mode
      when .none?
        append_chat_review_text(lines, "Editor context: None (0 bytes)", width)
      when .project_navigation?
        append_chat_navigation_review_scope(lines, width)
        append_chat_review_text(lines,
          "Editor source context: 0 bytes; no new editor text is attached or readable. Reviewed conversation history is still sent. To read a file, select Project navigation + read and review that exact file in a separate Send", width)
      when .project_navigation_read?
        append_chat_navigation_review_scope(lines, width)
        source = capture.source_relative_path || "approved project file"
        marker = capture.source_modified ? " (unsaved buffer)" : ""
        append_chat_review_text(lines, "Initial editor context: 0 bytes (no source preview)", width)
        append_chat_review_text(lines,
          "Separately reviewed read scope: exact buffer #{source}#{marker}, ID #{context.buffer_id}, revision #{context.revision}", width)
        if range = context.source_range
          append_chat_review_range(lines, range, "whole exact buffer", true, width)
        end
        append_chat_review_text(lines,
          "Model may read bounded excerpts only from this exact buffer and revision; focusing/opening another file never retargets the read grant", width)
        append_chat_review_text(lines,
          "Read scope: 64 KiB/result, 512 KiB/session; max 16 calls, 4 requests, 4 calls/round", width)
      when .selection?, .active_buffer?
        source = capture.source_relative_path || "approved file"
        marker = capture.source_modified ? " (unsaved buffer)" : ""
        append_chat_review_text(lines, "Editor source: #{source}#{marker}, revision #{context.revision}", width)
        append_chat_review_text(lines, "Editor context: #{context.label}, #{context.bytesize} bytes (shown below)", width)
        if range = context.source_range
          append_chat_review_range(lines, range, context.mode.selection? ? "selection" : "whole_file", context.mode.active_buffer?, width)
        end
      when .buffer_tools?, .buffer_proposals?, .selection_proposals?
        source = capture.source_relative_path || "approved file"
        marker = capture.source_modified ? " (unsaved buffer)" : ""
        initial_bytes = context.mode.selection_proposals? ? context.bytesize : 0
        initial_detail = context.mode.selection_proposals? ? " (selected text shown below)" : ""
        append_chat_review_text(lines, "Initial editor context: #{initial_bytes} bytes#{initial_detail}", width)
        append_chat_review_text(lines, "Approved source: #{source}#{marker}, revision #{context.revision}", width)
        if context.mode.selection_proposals?
          range = context.source_range || raise "selection proposal review omitted its frozen range"
          append_chat_review_range(lines, range, "selection", false, width)
          append_chat_review_text(lines, "Model may read and propose edits only within this frozen selection", width)
        else
          if range = context.source_range
            append_chat_review_range(lines, range, "whole_file", true, width)
          end
          if context.mode.buffer_proposals?
            append_chat_review_text(lines, "Proposal scope: whole file; model may read bounded excerpts and propose edits", width)
          else
            append_chat_review_text(lines, "Model may read bounded excerpts from this exact buffer", width)
          end
        end
        append_chat_review_text(lines, "Read scope: 64 KiB/result, 512 KiB/session; max 16 calls, 4 requests, 4 calls/round", width)
        if context.mode.proposal_context?
          append_chat_review_text(lines, "One proposal attempt: at most 32 edits / 8 KiB tool request; manual review only; never auto-applied/saved", width)
        end
      end
      if entry = capture.lua_entry
        requested = entry.not_nil!.capabilities.map(&.wire_name).join(", ")
        effective_caps = chat_lua_effective_capabilities(entry.not_nil!, context.mode)
        effective = effective_caps.map(&.wire_name).join(", ")
        excluded = entry.not_nil!.capabilities.reject { |capability| effective_caps.includes?(capability) }
          .map(&.wire_name).join(", ")
        append_chat_review_text(lines, "Named Lua: one execution this turn only; output is returned to #{config.model}", width)
        append_chat_review_text(lines, "Frozen script: #{entry.not_nil!.name} (ID #{entry.not_nil!.id})", width)
        append_chat_review_text(lines, "SHA-256: #{entry.not_nil!.digest}", width)
        append_chat_review_text(lines, "Requested capabilities: #{requested.empty? ? "none" : requested}", width)
        append_chat_review_text(lines, "Effective capabilities: #{effective.empty? ? "none" : effective}", width)
        append_chat_review_text(lines, "Excluded capabilities: #{excluded.empty? ? "none" : excluded}", width)
        append_chat_review_text(lines,
          "Limits: 64 KiB source, 8 MiB tracked Lua heap, 5 s, 16 KiB output; Chat shares 16 calls / 512 KiB result budget", width)
        append_chat_review_text(lines, "Script source (frozen locally; not sent to provider):", width)
        lines.concat(chat_wrap_text(capture.lua_source || "", width))
      end
      lines << ""
      request.history.each_with_index do |message, index|
        role = message.role.user? ? "User" : "Assistant"
        append_chat_review_text(lines, "Previous #{role} message #{index + 1}:", width)
        lines.concat(chat_wrap_text(message.text, width))
      end
      append_chat_review_text(lines, "Current prompt:", width)
      lines.concat(chat_wrap_text(request.text, width))
      unless context.text.empty?
        append_chat_review_text(lines, "Editor context text:", width)
        lines.concat(chat_wrap_text(context.text, width))
      end
      lines
    end

    private def append_chat_navigation_review_scope(lines : Array(String), width : Int32) : Nil
      append_chat_review_text(lines,
        "Project access: bounded project-relative paths and live-buffer metadata may be listed/searched", width)
      append_chat_review_text(lines,
        "Navigation: files may be opened or focused for you; this can change the visible file", width)
      append_chat_review_text(lines,
        "No proposals, Lua scripts or debugger access are authorized", width)
    end

    private def append_chat_review_range(lines : Array(String), range : Chat::SourceRange,
                                         scope : String, informational : Bool, width : Int32) : Nil
      description = informational ? "Informational editor selection; access scope: #{scope}" : "Selection scope: #{scope}"
      append_chat_review_text(lines,
        "#{description}: #{range.start_line}:#{range.start_column}–#{range.end_line}:#{range.end_column} (1-based lines, 0-based Unicode codepoint columns, end-exclusive)", width)
    end

    private def append_chat_review_text(lines : Array(String), text : String, width : Int32) : Nil
      lines.concat(chat_wrap_text(text, width))
    end

    private def chat_wrap_text(text : String, width : Int32) : Array(String)
      safe = chat_safe_display(text, preserve_newlines: true)
      rows = [] of String
      row = String::Builder.new
      used = 0
      limit = [width, 1].max
      flush = -> {
        rows << row.to_s
        row = String::Builder.new
        used = 0
      }
      safe.each_grapheme do |grapheme|
        glyph = grapheme.to_s
        if glyph == "\n"
          flush.call
          next
        end
        glyph_width = Tui::Unicode.grapheme_width(glyph)
        if used > 0 && used + glyph_width > limit
          flush.call
        end
        row << glyph
        used += glyph_width
      end
      rows << row.to_s unless row.empty?
      rows << "" if rows.empty?
      rows
    end

    private def chat_safe_display(value : String, preserve_newlines : Bool = false) : String
      return "[invalid UTF-8]" unless value.valid_encoding?
      String.build do |output|
        value.each_char do |char|
          code = char.ord
          if char == '\n' && preserve_newlines
            output << '\n'
          elsif char == '\t'
            output << "\\t"
          elsif code < 0x20 || code.in?(0x7f..0x9f) || code == 0x061c ||
                code.in?(0x200e..0x200f) || code.in?(0x202a..0x202e) ||
                code.in?(0x2028..0x2029) || code.in?(0x2060..0x206f) ||
                code == 0x200b || code == 0xfeff || code.in?(0xfff9..0xfffb)
            output << "\\u{" << code.to_s(16) << "}"
          else
            output << char
          end
        end
      end
    end

    private def chat_safe_editable_input(input : EditableInput) : EditableInput
      mapping = [0]
      display_length = 0
      value = String.build do |output|
        input.value.each_char do |char|
          safe = chat_safe_display(char.to_s)
          output << safe
          display_length += safe.size
          mapping << display_length
        end
      end
      projected = EditableInput.new(value)
      projected.cursor = mapping[input.cursor]? || value.size
      if selection = input.selection_range
        lower = mapping[selection[0]]? || 0
        upper = mapping[selection[1]]? || value.size
        cursor = mapping[input.cursor]? || value.size
        anchor = input.cursor == selection[0] ? upper : lower
        projected.select_range(anchor, cursor)
      end
      projected
    end
  end
end
