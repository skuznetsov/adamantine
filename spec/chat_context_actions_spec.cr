require "spec"
require "file_utils"
require "random/secure"
require "crystal_tui"

require "../src/adamantine/app"

private class ChatContextActionHandle < Adamantine::Chat::Handle
  getter tool_results : Array({String, String})

  def initialize
    @tool_results = [] of {String, String}
  end

  def cancel : Nil
  end

  def deliver_tool_result(call_id : String, result_json : String) : Nil
    @tool_results << {call_id, result_json}
  end
end

private class ChatContextActionTransport < Adamantine::Chat::Transport
  getter requests : Array(Adamantine::Chat::Request)
  getter callbacks : Array(Proc(Adamantine::Chat::Event, Nil))
  getter handles : Array(ChatContextActionHandle)

  def initialize
    @requests = [] of Adamantine::Chat::Request
    @callbacks = [] of Proc(Adamantine::Chat::Event, Nil)
    @handles = [] of ChatContextActionHandle
  end

  def available? : Bool
    true
  end

  def external? : Bool
    true
  end

  def start(request : Adamantine::Chat::Request,
            on_event : Proc(Adamantine::Chat::Event, Nil)) : Adamantine::Chat::Handle
    @requests << request
    @callbacks << on_event
    handle = ChatContextActionHandle.new
    @handles << handle
    handle
  end

  def emit(index : Int32, event : Adamantine::Chat::Event) : Nil
    @callbacks[index].call(event)
  end
end

private class ChatContextActionApp < Adamantine::App
  def render_public(width : Int32 = 112, height : Int32 = 32) : Tui::Buffer
    mount_headless(width, height)
    buffer = Tui::Buffer.new(width, height)
    render(buffer, Tui::Rect.new(0, 0, width, height))
    buffer
  end

  def render_chat_panel_public(width : Int32 = 112, height : Int32 = 32) : String
    buffer = render_public(width, height)
    panel = @chat_panel || raise "Chat panel is unavailable"
    rect = panel.rect
    (rect.y...rect.bottom).map do |y|
      (rect.x...rect.right).map { |x| buffer.get(x, y).glyph }.join
    end.join("\n")
  end

  def render_chat_panel_isolated_public(width : Int32, height : Int32) : String
    panel = @chat_panel || raise "Chat panel is unavailable"
    rect = Tui::Rect.new(0, 0, width, height)
    buffer = Tui::Buffer.new(width, height)
    panel.rect = rect
    panel.render(buffer, rect)
    (rect.y...rect.bottom).map do |y|
      (rect.x...rect.right).map { |x| buffer.get(x, y).glyph }.join
    end.join("\n")
  end

  def open_file_public(path : Path) : Bool
    open_file(path)
  end

  def split_right_public : Bool
    split_editor_right
  end

  def activate_group_public(group : Int32) : Nil
    tabs = group == 1 ? @right_editor_tabs : @editor_tabs
    raise "requested editor group is unavailable" unless tabs
    activate_editor_group_internal(tabs.not_nil!)
  end

  def editor_public(path : Path) : Adamantine::EditingTextEditor
    editor = @document_session.open_buffers[path.to_s]?.try(&.editor.as?(Adamantine::EditingTextEditor))
    editor || raise "missing editor for #{path}"
  end

  def select_public(start_line : Int32, start_column : Int32,
                    end_line : Int32, end_column : Int32) : Nil
    editing = active_editor_internal.as?(Adamantine::EditingTextEditor) || raise "no active editor"
    editing.select_range(start_line, start_column, end_line, end_column)
  end

  def dispatch_public(command : String) : Nil
    execute_command(command)
  end

  def capture_public(event : Tui::Event) : Bool
    on_capture(event)
  end

  def open_palette_public : Nil
    open_command_palette("")
  end

  def palette_titles_public : Array(String)
    @command_palette.candidates.map(&.title)
  end

  def open_quick_actions_public : Nil
    open_quick_actions_menu
  end

  def quick_action_labels_public : Array(String)
    @context_menu.actions.map(&.label)
  end

  def choose_quick_action_public(label : String) : Nil
    index = @context_menu.actions.index { |action| action.label == label } ||
            raise "missing Quick Action #{label.inspect}"
    index.times do
      raise "Quick Actions navigation was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Down))
    end
    raise "Quick Action was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
  end

  def open_chat_context_public : Bool
    chat_context_action
  end

  def choose_chat_context_public(label : String) : Nil
    raise "Chat context action was not handled" unless chat_context_action
    index = @context_menu.actions.index { |action| action.label == label } ||
            raise "missing Chat context action #{label.inspect}"
    index.times do
      raise "Chat context navigation was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Down))
    end
    raise "Chat context selection was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
  end

  def choose_palette_entry_public(label : String) : Nil
    index = @command_palette.candidates.index { |entry| entry.title == label } ||
            raise "missing command palette entry #{label.inspect}"
    @command_palette.selected_index = index
    raise "command palette entry was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
  end

  def context_mode_public : Adamantine::Chat::ContextMode
    @chat_context_mode
  end

  def proposal_open_public? : Bool
    @lsp_popup.chat_proposal_open?
  end

  def popup_title_public : String
    @lsp_popup.title
  end

  def active_mode_public : String
    active_input_mode.to_s
  end

  def command_palette_active_public? : Bool
    command_palette_active?
  end

  def focus_editor_public : Bool
    focus_editor_action
  end

  def remap_quick_actions_to_escape_public : Nil
    @key_bindings["app.quick_actions"] = ["escape"]
  end

  def remap_command_palette_public(binding : String) : Nil
    @key_bindings["app.command_palette"] = [binding]
  end

  def context_menu_open_public? : Bool
    @context_menu.open
  end

  def retire_editor_tools_context_public : Nil
    retire_editor_tools_context
  end

  def review_active_public? : Bool
    chat_review_active?
  end

  def send_review_public : Bool
    chat_submit_action
  end

  def lua_selected_public? : Bool
    !chat_lua_selected_entry.nil?
  end

  def status_public : String
    @status_log.entries.map(&.message).join("\n")
  end
end

private def with_chat_context_action_app(with_lua : Bool = false, &)
  Tui::App.clear_overlays
  Tui::Widget.focused_widget = nil
  root = Path.new(Dir.tempdir, "adamantine-chat-context-action-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  config = root / "settings.json"
  File.write(config, %({"chat":{"enabled":true,"endpoint":"https://example.test/v1/chat/completions","model":"explicit-test-model","key_env":"CHAT_CONTEXT_ACTION_TEST_KEY","max_completion_tokens":128}}))
  lua_catalog = if with_lua
                  lua_root = root / "user-lua"
                  Dir.mkdir_p(lua_root / "scripts")
                  File.write(lua_root / "manifest.json", {
                    "version" => 1,
                    "scripts" => [{
                      "id"           => "frozen-fixture",
                      "name"         => "Frozen Fixture",
                      "file"         => "frozen.lua",
                      "capabilities" => ["read_editor", "propose_edits"],
                    }],
                  }.to_json)
                  File.write(lua_root / "scripts" / "frozen.lua", "return true\n")
                  Adamantine::LuaScripts::Catalog.new(config_root: lua_root)
                else
                  nil
                end
  previous_key = ENV["CHAT_CONTEXT_ACTION_TEST_KEY"]?
  ENV["CHAT_CONTEXT_ACTION_TEST_KEY"] = "synthetic-chat-context-action-test-key"
  transport = ChatContextActionTransport.new
  app = ChatContextActionApp.new(
    project_root: root,
    lsp_command: "",
    keymap_path: config.to_s,
    session_enabled: false,
    recovery_root: root / "recovery",
    clipboard_backend: Adamantine::Clipboard::UnsupportedBackend.new,
    chat_transport: transport,
    lua_script_catalog: lua_catalog
  )
  app.render_public
  yield app, transport, root
ensure
  app.try &.quit(force: true)
  Tui::App.clear_overlays
  Tui::Widget.focused_widget = nil
  FileUtils.rm_rf(root) if root
  if previous_key
    ENV["CHAT_CONTEXT_ACTION_TEST_KEY"] = previous_key
  else
    ENV.delete("CHAT_CONTEXT_ACTION_TEST_KEY")
  end
end

private def chat_context_action_surface(buffer : Tui::Buffer) : String
  (0...buffer.height).map do |y|
    (0...buffer.width).map { |x| buffer.get(x, y).glyph }.join
  end.join("\n")
end

private def chat_context_action_proposal_request(
  request : Adamantine::Chat::Request,
  replacement : String = "X",
  call_id : String = "context-action-proposal",
) : String
  context = request.context
  raise "approved proposal context omitted buffer identity" unless context.buffer_id && context.revision
  {
    "id"        => call_id,
    "name"      => "editor.propose_edits",
    "arguments" => {
      "buffer_id" => context.buffer_id.not_nil!,
      "revision"  => context.revision.not_nil!,
      "edits"     => [{
        "start_line"   => 1,
        "start_column" => 4,
        "end_line"     => 1,
        "end_column"   => 5,
        "new_text"     => replacement,
      }],
    },
  }.to_json
end

private def stage_chat_context_action_proposal_preview(
  app : ChatContextActionApp,
  transport : ChatContextActionTransport,
  root : Path,
) : Tuple(Path, String)
  source = root / "fixture.cr"
  original = "aaaTARGETzzz\n"
  File.write(source, original)
  app.open_file_public(source).should be_true
  app.render_public
  app.select_public(0, 3, 0, 9)
  app.dispatch_public(":chat.propose_fix")
  app.send_review_public.should be_true
  app.capture_public(Tui::KeyEvent.new('y')).should be_true
  transport.requests.size.should eq(1)

  transport.emit(0, Adamantine::Chat::Event.tool_request("preview-call",
    chat_context_action_proposal_request(transport.requests.first, call_id: "preview-call")))
  app.capture_public(Tui::WakeupEvent.new).should be_true
  transport.emit(0, Adamantine::Chat::Event.complete)
  app.capture_public(Tui::WakeupEvent.new).should be_true
  app.proposal_open_public?.should be_true
  {source, original}
end

private def start_chat_context_action_read_turn(
  app : ChatContextActionApp,
  transport : ChatContextActionTransport,
  root : Path,
) : Path
  source = root / "fixture.cr"
  File.write(source, "aaaTARGETzzz\n")
  app.open_file_public(source).should be_true
  app.select_public(0, 3, 0, 9)
  app.open_chat_context_public.should be_true
  app.choose_chat_context_public("Buffer read tools")
  app.chat_panel.composer.text = "Read the current buffer."
  app.chat_focus_action.should be_true
  app.send_review_public.should be_true
  app.capture_public(Tui::KeyEvent.new('y')).should be_true
  transport.requests.size.should eq(1)
  app.chat_panel.frontend.active?.should be_true
  source
end

describe "selection-scoped Chat context actions" do
  it "allows F1 while only an ordinary tool-context receipt is active" do
    with_chat_context_action_app do |app, transport, root|
      source = start_chat_context_action_read_turn(app, transport, root)
      original_draft = app.chat_panel.composer.text

      app.dispatch_public(":chat.explain_selection")
      # An accepted send clears its one-shot context; the refused shortcut
      # must not prepare a replacement while the request is active.
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)
      app.chat_panel.composer.text.should eq(original_draft)
      app.chat_panel.frontend.active?.should be_true

      app.capture_public(Tui::KeyEvent.new(Tui::Key::F1)).should be_true
      app.command_palette_active_public?.should be_true
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.command_palette_active_public?.should be_false
      app.chat_panel.frontend.active?.should be_true
      app.editor_public(source).text.should eq("aaaTARGETzzz\n")
      transport.requests.size.should eq(1)
    end
  end

  it "allows Quick Actions while only an ordinary tool-context receipt is active" do
    with_chat_context_action_app do |app, transport, root|
      start_chat_context_action_read_turn(app, transport, root)
      app.focus_editor_public.should be_true

      app.capture_public(Tui::KeyEvent.new(Tui::Key::Enter, Tui::Modifiers::Shift)).should be_true
      app.context_menu_open_public?.should be_true
      app.quick_action_labels_public.should_not be_empty
      app.chat_panel.frontend.active?.should be_true
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.context_menu_open_public?.should be_false
      app.chat_panel.frontend.active?.should be_true
      transport.requests.size.should eq(1)
    end
  end

  it "keeps Chat cancellation available when command-palette Escape is remapped during proposal generation" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      original = "aaaTARGETzzz\n"
      File.write(source, original)
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.propose_fix")
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)
      app.chat_panel.frontend.active?.should be_true

      transport.emit(0, Adamantine::Chat::Event.tool_request("staged-cancel-call",
        chat_context_action_proposal_request(transport.requests.first, call_id: "staged-cancel-call")))
      app.capture_public(Tui::WakeupEvent.new).should be_true
      transport.handles.first.tool_results.last[0].should eq("staged-cancel-call")
      app.chat_panel.frontend.active?.should be_true
      app.proposal_open_public?.should be_false

      app.remap_command_palette_public("escape")
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true

      app.chat_panel.frontend.active?.should be_false
      app.command_palette_active_public?.should be_false
      app.proposal_open_public?.should be_false
      app.editor_public(source).text.should eq(original)
      File.read(source).should eq(original)
      transport.requests.size.should eq(1)
    end
  end

  it "dispatches Explain selection as read-only selected context without contacting the provider" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "src" / "fixture.cr"
      Dir.mkdir_p(source.parent)
      File.write(source, "before TARGET after\nOUTSIDE_SENTINEL\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 7, 0, 13)

      app.dispatch_public(":chat.explain_selection")

      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::Selection)
      app.chat_panel.composer.text.should_not be_empty
      app.chat_panel.composer.text.should_not contain("TARGET")
      app.chat_panel.composer.text.should_not contain("OUTSIDE_SENTINEL")
      app.send_review_public.should be_true
      app.review_active_public?.should be_true
      transport.requests.should be_empty
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.first.context.text.should eq("TARGET")
      transport.requests.first.context.source_path.should eq("src/fixture.cr")
      transport.requests.first.text.should_not contain("OUTSIDE_SENTINEL")
    end
  end

  it "shows both selection actions in F1 and Quick Actions without shifting the first four slots" do
    with_chat_context_action_app do |app, _transport, _root|
      app.capture_public(Tui::KeyEvent.new(Tui::Key::F1)).should be_true
      titles = app.palette_titles_public
      titles.any?(&.matches?(/explain.*selection/i)).should be_true
      titles.any?(&.matches?(/propose.*selection/i)).should be_true

      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.open_quick_actions_public
      labels = app.quick_action_labels_public
      labels[0, 4].should eq(["Find in file", "Find backward", "Find in project", "Replace text"])
      labels.any?(&.matches?(/explain.*selection/i)).should be_true
      labels.any?(&.matches?(/propose.*selection/i)).should be_true
    end
  end

  it "prepares Propose fix with selected proposal authority but sends only after explicit review approval" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "src" / "fixture.cr"
      Dir.mkdir_p(source.parent)
      File.write(source, "aaaTARGETzzz\nOUTSIDE_SENTINEL\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)

      app.dispatch_public(":chat.propose_fix")

      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::SelectionProposals)
      app.chat_panel.composer.text.should_not be_empty
      app.chat_panel.composer.text.should_not contain("TARGET")
      panel = app.render_chat_panel_public
      panel.should contain("Selection + Propose")
      panel.should contain("fixture.cr")
      panel.should contain("Lua:None")
      panel.should_not contain("TARGET")
      transport.requests.should be_empty
      app.send_review_public.should be_true
      app.review_active_public?.should be_true
      transport.requests.should be_empty
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)
      request = transport.requests.first
      request.context.mode.should eq(Adamantine::Chat::ContextMode::SelectionProposals)
      request.context.text.should eq("TARGET")
      request.text.should_not contain("OUTSIDE_SENTINEL")
    end
  end

  it "preserves an existing draft and its undo history while preparing the selection action" do
    with_chat_context_action_app do |app, _transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      composer = app.chat_panel.composer
      composer.text = "manual question"
      composer.insert_text(" plus detail")
      retained = composer.text

      app.dispatch_public(":chat.explain_selection")

      composer.text.should eq(retained)
      composer.undo.should be_true
      composer.text.should eq("manual question")
    end
  end

  it "does not fall back to a file when Explain or Propose has no usable selection" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "WHOLE_FILE_SENTINEL\n")
      app.open_file_public(source).should be_true
      app.chat_panel.composer.text = "keep this draft"

      app.dispatch_public(":chat.explain_selection")
      app.chat_panel.composer.text.should eq("keep this draft")
      app.status_public.downcase.should contain("selection")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)

      app.dispatch_public(":chat.propose_fix")
      app.chat_panel.composer.text.should eq("keep this draft")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)
      transport.requests.should be_empty
      panel = app.render_chat_panel_public
      panel.should contain("None")
      panel.should_not contain("fixture.cr")
      panel.should_not contain("WHOLE_FILE_SENTINEL")
    end
  end

  it "does not fall back to an unopened file when no editor context exists" do
    with_chat_context_action_app do |app, transport, _root|
      app.chat_panel.composer.text = "keep this draft"

      app.dispatch_public(":chat.explain_selection")
      app.chat_panel.composer.text.should eq("keep this draft")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)

      app.dispatch_public(":chat.propose_fix")
      app.chat_panel.composer.text.should eq("keep this draft")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)
      panel = app.render_chat_panel_public
      panel.should contain("None")
      panel.should contain("Lua:None")
      panel.should_not contain("fixture.cr")
      transport.requests.should be_empty
    end
  end

  it "refuses action-time selection ABA before review without recapturing or losing the draft" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      retained = app.chat_panel.composer.text

      app.select_public(0, 0, 0, 1)
      app.select_public(0, 3, 0, 9)
      app.send_review_public.should be_true

      app.review_active_public?.should be_false
      app.chat_panel.composer.text.should eq(retained)
      app.status_public.downcase.should contain("stale")
      app.render_chat_panel_public.should contain("STALE")
      transport.requests.should be_empty
    end
  end

  it "allows draft edits after preparation but refuses selection drift at the review approval boundary" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.chat_panel.composer.text = "custom reviewed question"
      app.send_review_public.should be_true
      app.review_active_public?.should be_true

      app.select_public(0, 0, 0, 1)
      app.select_public(0, 3, 0, 9)
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      app.review_active_public?.should be_false
      app.chat_panel.composer.text.should eq("custom reviewed question")
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "allows an edited draft while retaining the action-time source and selection receipt" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.chat_panel.composer.text = "my reviewed question"
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.text.should eq("my reviewed question")
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.first.context.text.should eq("TARGET")
    end
  end

  it "refuses source edit-then-Undo ABA before review even when bytes match again" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      original = "aaaTARGETzzz\n"
      File.write(source, original)
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      retained = app.chat_panel.composer.text

      editor = app.editor_public(source)
      editor.insert_text("temporary source mutation")
      editor.undo.should be_true
      editor.text.should eq(original)
      app.send_review_public.should be_true

      app.review_active_public?.should be_false
      app.chat_panel.composer.text.should eq(retained)
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "keeps the frozen selection across review cancellation and allows retry" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      retained = app.chat_panel.composer.text
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.review_active_public?.should be_false
      app.chat_panel.composer.text.should eq(retained)
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.should be_empty

      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)
      transport.requests.first.context.text.should eq("TARGET")
    end
  end

  it "preserves a stale action binding after review cancellation instead of refreshing it" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      retained = app.chat_panel.composer.text
      app.send_review_public.should be_true
      app.select_public(0, 0, 0, 1)
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.chat_panel.composer.text.should eq(retained)
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.should be_empty

      app.send_review_public.should be_true
      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "invalidates the action binding when the active view leaves and returns to the same editor" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.split_right_public.should be_true
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.activate_group_public(1)
      app.activate_group_public(0)
      app.chat_focus_action.should be_true
      app.send_review_public.should be_true

      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "invalidates a tab away-and-back before review" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      other = root / "other.cr"
      File.write(source, "aaaTARGETzzz\n")
      File.write(other, "other buffer\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.open_file_public(other).should be_true
      app.open_file_public(source).should be_true
      app.chat_focus_action.should be_true
      app.send_review_public.should be_true

      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "invalidates a group away-and-back between review and approval" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.split_right_public.should be_true
      app.activate_group_public(0)
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.send_review_public.should be_true
      app.review_active_public?.should be_true

      app.activate_group_public(1)
      app.activate_group_public(0)
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "invalidates a tab away-and-back between review and approval" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      other = root / "other.cr"
      File.write(source, "aaaTARGETzzz\n")
      File.write(other, "other buffer\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.send_review_public.should be_true
      app.review_active_public?.should be_true

      app.open_file_public(other).should be_true
      app.open_file_public(source).should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "refuses source edit-then-Undo ABA between review and approval" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      original = "aaaTARGETzzz\n"
      File.write(source, original)
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.send_review_public.should be_true
      editor = app.editor_public(source)
      editor.insert_text("temporary source mutation")
      editor.undo.should be_true
      editor.text.should eq(original)
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      app.review_active_public?.should be_false
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "allows explicit Chat context selection to rebind a stale shortcut capture" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.select_public(0, 0, 0, 1)
      app.select_public(0, 3, 0, 9)
      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Selection")
      app.send_review_public.should be_true
      app.review_active_public?.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.first.context.text.should eq("TARGET")
    end
  end

  it "refuses a prepared selection after the project-root epoch is retired" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")

      app.retire_editor_tools_context_public
      app.chat_context_summary.should contain("STALE")
      app.send_review_public.should be_true

      app.review_active_public?.should be_false
      app.render_chat_panel_public.should contain("STALE")
      app.status_public.downcase.should contain("stale")
      transport.requests.should be_empty
    end
  end

  it "clears a stale Lua script only after shortcut preflight successfully prepares" do
    with_chat_context_action_app(with_lua: true) do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Buffer read tools + Lua…")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::BufferTools)
      app.choose_palette_entry_public("Frozen Fixture")
      app.lua_selected_public?.should be_true
      app.render_chat_panel_public.should contain("Frozen Fixture")

      app.dispatch_public(":chat.explain_selection")
      app.lua_selected_public?.should be_true
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::BufferTools)
      transport.requests.should be_empty

      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.lua_selected_public?.should be_false
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::Selection)
      app.render_chat_panel_public.should contain("Lua:None")
    end
  end

  it "does not carry a named Lua grant across New conversation or later tool-context selection" do
    with_chat_context_action_app(with_lua: true) do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Buffer read tools + Lua…")
      app.choose_palette_entry_public("Frozen Fixture")
      app.lua_selected_public?.should be_true
      app.render_chat_panel_public.should contain("Frozen Fixture")

      app.dispatch_public(":chat.new_conversation")
      app.lua_selected_public?.should be_false
      summary = app.chat_context_summary
      summary.should contain("Lua:None")
      summary.should_not contain("Frozen Fixture")

      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Buffer read tools")
      app.lua_selected_public?.should be_false
      app.render_chat_panel_public.should contain("Lua:None")
      app.chat_panel.composer.text = "read the current buffer"
      app.chat_focus_action.should be_true
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::BufferTools)
      transport.requests.first.context.lua_script_grant.should be_nil
    end
  end

  it "drops a named Lua grant when rebinding from BufferTools to SelectionProposals" do
    with_chat_context_action_app(with_lua: true) do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Buffer read tools + Lua…")
      app.choose_palette_entry_public("Frozen Fixture")
      app.lua_selected_public?.should be_true

      app.open_chat_context_public.should be_true
      app.choose_chat_context_public("Selection proposals (read + propose)")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::SelectionProposals)
      app.lua_selected_public?.should be_false
      app.render_chat_panel_public.should contain("Lua:None")
      app.chat_panel.composer.text = "propose a selected change"
      app.chat_focus_action.should be_true
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::SelectionProposals)
      transport.requests.first.context.lua_script_grant.should be_nil
    end
  end

  it "clears pending shortcut authority on New conversation" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.dispatch_public(":chat.new_conversation")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::None)
      app.chat_panel.composer.text.should be_empty

      app.chat_panel.composer.text = "ordinary question"
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::None)
      transport.requests.first.context.text.should be_empty
    end
  end

  it "renders bounded semantic context without selected bytes and clips safely on tiny surfaces" do
    with_chat_context_action_app do |app, _transport, root|
      source = root / "src" / "fixture.cr"
      Dir.mkdir_p(source.parent)
      File.write(source, "before TARGET after\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 7, 0, 13)
      app.dispatch_public(":chat.explain_selection")

      panel = app.render_chat_panel_public
      panel.should contain("Selection")
      panel.should contain("src/fixture.cr")
      panel.should contain("1:7")
      panel.should contain("1:13")
      panel.should_not contain("TARGET")
      app.dispatch_public(":chat.new_conversation")
      none_summary = app.render_chat_panel_public
      none_summary.should contain("None")
      none_summary.should contain("Lua:None")
      none_summary.should_not contain("fixture.cr")
      none_summary.should_not contain("TARGET")
      app.chat_focus_action.should be_true
      tiny = app.render_chat_panel_isolated_public(18, 6)
      tiny.size.should be > 0
    end
  end

  it "escapes bidi filename controls in the bounded selection summary" do
    with_chat_context_action_app do |app, _transport, root|
      source = root / "src" / "fixture\u202e\u2066.cr"
      Dir.mkdir_p(source.parent)
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")

      panel = app.render_chat_panel_public
      panel.should contain("Selection")
      panel.should contain("Lua:None")
      panel.should contain("1:3–1:9")
      panel.should contain("fixture\\u{202e}\\u{2066}.cr")
      panel.should_not contain("\u202e")
      panel.should_not contain("\u2066")
      panel.should_not contain("TARGET")
    end
  end

  it "keeps stale and Lua status visible ahead of a long path at normal terminal width" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "packages" / "long-component-name" / "another-deep-component" /
               "fixture_context_action_with_a_long_name.cr"
      Dir.mkdir_p(source.parent)
      File.write(source, "aaaTARGETzzz\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.explain_selection")
      app.select_public(0, 0, 0, 1)
      app.select_public(0, 3, 0, 9)
      app.send_review_public.should be_true

      panel = app.render_chat_panel_public(80, 32)
      panel.should contain("STALE")
      panel.should contain("Lua:None")
      panel.should_not contain("TARGET")
      transport.requests.should be_empty
    end
  end

  it "guards F1 and raw selection actions while a proposed-edits preview is pending" do
    with_chat_context_action_app do |app, transport, root|
      source = root / "fixture.cr"
      original = "aaaTARGETzzz\n"
      File.write(source, original)
      app.open_file_public(source).should be_true
      app.select_public(0, 3, 0, 9)
      app.dispatch_public(":chat.propose_fix")
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true
      transport.requests.size.should eq(1)

      transport.emit(0, Adamantine::Chat::Event.tool_request("preview-call",
        chat_context_action_proposal_request(transport.requests.first, call_id: "preview-call")))
      app.capture_public(Tui::WakeupEvent.new).should be_true
      transport.handles.first.tool_results.last[0].should eq("preview-call")
      transport.emit(0, Adamantine::Chat::Event.complete)
      app.capture_public(Tui::WakeupEvent.new).should be_true
      unless app.proposal_open_public?
        raise "proposal preview did not open; status=#{app.status_public.inspect}; tool_results=#{transport.handles.first.tool_results.inspect}"
      end
      editor = app.editor_public(source)
      editor.text.should eq(original)

      app.capture_public(Tui::KeyEvent.new(Tui::Key::F1)).should be_true
      app.proposal_open_public?.should be_true
      editor.text.should eq(original)
      transport.requests.size.should eq(1)

      app.capture_public(Tui::KeyEvent.new(Tui::Key::Enter, Tui::Modifiers::Shift)).should be_true
      app.proposal_open_public?.should be_true
      editor.text.should eq(original)
      transport.requests.size.should eq(1)

      app.dispatch_public(":chat.explain_selection")
      app.proposal_open_public?.should be_true
      app.dispatch_public(":chat.propose_fix")
      app.proposal_open_public?.should be_true
      editor.text.should eq(original)
      transport.requests.size.should eq(1)

      app.remap_quick_actions_to_escape_public
      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.proposal_open_public?.should be_false
      app.context_menu_open_public?.should be_false
      editor.text.should eq(original)
      transport.requests.size.should eq(1)
    end
  end

  it "routes a remapped command-palette Escape through the pending proposal preview" do
    with_chat_context_action_app do |app, transport, root|
      source, original = stage_chat_context_action_proposal_preview(app, transport, root)
      app.remap_command_palette_public("escape")

      app.capture_public(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.proposal_open_public?.should be_false
      app.context_menu_open_public?.should be_false
      app.editor_public(source).text.should eq(original)
      File.read(source).should eq(original)
      transport.requests.size.should eq(1)
    end
  end

  it "routes a remapped command-palette Enter through the pending proposal preview" do
    with_chat_context_action_app do |app, transport, root|
      source, original = stage_chat_context_action_proposal_preview(app, transport, root)
      app.remap_command_palette_public("enter")

      app.capture_public(Tui::KeyEvent.new(Tui::Key::Enter)).should be_true
      app.proposal_open_public?.should be_false
      app.context_menu_open_public?.should be_false
      app.editor_public(source).text.should eq("aaaTXRGETzzz\n")
      File.read(source).should eq(original)
      transport.requests.size.should eq(1)
    end
  end
end
