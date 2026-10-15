require "spec"
require "file_utils"
require "json"
require "random/secure"
require "crystal_tui"

require "../src/adamantine/app"

private class ChatNavigationAppHandle < Adamantine::Chat::Handle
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

private class ChatNavigationAppTransport < Adamantine::Chat::Transport
  getter requests : Array(Adamantine::Chat::Request)
  getter callbacks : Array(Proc(Adamantine::Chat::Event, Nil))
  getter handles : Array(ChatNavigationAppHandle)

  def initialize
    @requests = [] of Adamantine::Chat::Request
    @callbacks = [] of Proc(Adamantine::Chat::Event, Nil)
    @handles = [] of ChatNavigationAppHandle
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
    handle = ChatNavigationAppHandle.new
    @handles << handle
    handle
  end

  def emit(index : Int32, event : Adamantine::Chat::Event) : Nil
    @callbacks[index].call(event)
  end
end

private class ChatNavigationApp < Adamantine::App
  @captured_sessions = [] of Adamantine::EditorTools::Session

  def render_public(width : Int32 = 112, height : Int32 = 32) : Tui::Buffer
    mount_headless(width, height)
    buffer = Tui::Buffer.new(width, height)
    render(buffer, Tui::Rect.new(0, 0, width, height))
    buffer
  end

  def open_file_public(path : Path) : Bool
    open_file(path)
  end

  def close_file_public(path : Path) : Nil
    close_tab(path.to_s)
  end

  def buffer_public(path : Path) : Adamantine::OpenBuffer
    @document_session.open_buffers[path.to_s]? || raise "missing open buffer: #{path}"
  end

  def buffer_paths_public : Array(String)
    @document_session.open_buffers.keys.sort
  end

  def tab_paths_public : Array(Array(String))
    editor_tab_groups.map { |panel| panel.tabs.map(&.id) }
  end

  def active_path_public : String?
    current_buffer.try(&.path.to_s)
  end

  def select_public(start_line : Int32, start_column : Int32,
                    end_line : Int32, end_column : Int32) : Nil
    editor = active_editor_internal.as?(Adamantine::EditingTextEditor) || raise "no active editor"
    editor.select_range(start_line, start_column, end_line, end_column)
  end

  def dispatch_public(command : String) : Nil
    execute_command(command)
  end

  def run_command_public(command : String) : Nil
    on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
    on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
    command.each_char { |char| on_capture(Tui::KeyEvent.new(char)) }
    on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
  end

  def capture_public(event : Tui::Event) : Bool
    on_capture(event)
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
    raise "palette entry was not handled" unless on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
  end

  def context_mode_public : Adamantine::Chat::ContextMode
    @chat_context_mode
  end

  def context_summary_public : String
    chat_context_summary
  end

  def review_lines_public : String
    @chat_review_lines.join(" ")
  end

  def captured_session_public : Adamantine::EditorTools::Session
    @captured_sessions.last? || raise "approved Chat navigation session was not constructed"
  end

  # Capture only the session created synchronously by Frontend during a real,
  # reviewed Send. Direct session construction after approval has expired is
  # deliberately not exposed as a test shortcut.
  def chat_context_session(context : Adamantine::Chat::SubmissionContext) : Adamantine::EditorTools::Session
    session = super(context)
    @captured_sessions << session
    session
  end

  def lua_selected_public? : Bool
    !chat_lua_selected_entry.nil?
  end

  def send_review_public : Bool
    chat_submit_action
  end

  def settings_action_public : Bool
    chat_settings_action
  end

  def open_context_public : Bool
    chat_context_action
  end

  def open_settings_public : Nil
    open_settings_dialog
  end

  def input_mode_public : String
    active_input_mode.to_s
  end

  def project_root_public : String
    @project_root.to_s
  end

  def new_conversation_public : Nil
    @chat_panel.not_nil!.frontend.new_conversation
  end

  def cancel_chat_public : Bool
    @chat_panel.not_nil!.frontend.cancel
  end

  def replace_provider_public : Nil
    chat_provider_transport_changed(Adamantine::Chat::ProviderConfig.new(
      enabled: true,
      endpoint: "http://127.0.0.1:1/v1/chat/completions",
      model: "replacement-navigation-test-model",
      key_env: "",
      max_completion_tokens: 64
    ))
  end
end

private def with_chat_navigation_app(with_lua : Bool = false, &)
  Tui::App.clear_overlays
  Tui::Widget.focused_widget = nil
  root = Path.new(Dir.tempdir, "adamantine-chat-navigation-app-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(root)
  config = root / "settings.json"
  File.write(config, %({"chat":{"enabled":true,"endpoint":"https://example.test/v1/chat/completions","model":"navigation-test-model","key_env":"CHAT_NAVIGATION_APP_TEST_KEY","max_completion_tokens":128}}))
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
  previous_key = ENV["CHAT_NAVIGATION_APP_TEST_KEY"]?
  ENV["CHAT_NAVIGATION_APP_TEST_KEY"] = "synthetic-chat-navigation-test-key"
  transport = ChatNavigationAppTransport.new
  app = ChatNavigationApp.new(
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
    ENV["CHAT_NAVIGATION_APP_TEST_KEY"] = previous_key
  else
    ENV.delete("CHAT_NAVIGATION_APP_TEST_KEY")
  end
end

private def chat_navigation_args(values : Hash(String, T)) : Hash(String, JSON::Any) forall T
  values.transform_values { |value| JSON::Any.new(value) }
end

private def chat_navigation_request_json(
  id : String,
  name : String,
  arguments : Hash(String, JSON::Any) = {} of String => JSON::Any,
) : String
  {"id" => id, "name" => name, "arguments" => arguments}.to_json
end

private def chat_navigation_call(
  session : Adamantine::EditorTools::Session,
  id : String,
  name : String,
  arguments : Hash(String, JSON::Any) = {} of String => JSON::Any,
) : Adamantine::EditorTools::Result
  session.invoke_json(chat_navigation_request_json(id, name, arguments))
end

private def chat_navigation_data(result : Adamantine::EditorTools::Result) : Hash(String, JSON::Any)
  result.data.try(&.as_h) || raise "navigation tool result omitted data: #{result.to_json}"
end

private def expect_chat_navigation_refusal(result : Adamantine::EditorTools::Result) : Nil
  result.ok?.should be_false
  result.data.should be_nil
end

private def start_chat_navigation_turn(
  app : ChatNavigationApp,
  transport : ChatNavigationAppTransport,
  context_label : String = "Project navigation",
  prompt : String = "Find and open the requested file.",
) : Adamantine::Chat::Request
  request_count = transport.requests.size
  app.choose_chat_context_public(context_label)
  app.chat_panel.composer.text = prompt
  app.chat_focus_action.should be_true
  app.send_review_public.should be_true
  transport.requests.size.should eq(request_count)
  app.capture_public(Tui::KeyEvent.new('y')).should be_true
  transport.requests.size.should eq(request_count + 1)
  transport.requests.last? || raise "approved navigation Send did not start"
end

private def chat_navigation_read_args(
  buffer_id : String,
  revision : String,
  start_line : Int32 = 1,
  line_count : Int32 = 16,
) : Hash(String, JSON::Any)
  chat_navigation_args({
    "buffer_id"  => buffer_id,
    "revision"   => revision,
    "start_line" => start_line,
    "line_count" => line_count,
  })
end

private def chat_navigation_status_json(handle : ChatNavigationAppHandle,
                                        index : Int32 = -1) : JSON::Any
  payload = handle.tool_results[index][1]
  JSON.parse(payload)
end

private def review_and_start_chat_navigation_turn(
  app : ChatNavigationApp,
  transport : ChatNavigationAppTransport,
  context_label : String,
  prompt : String = "Inspect the requested project file.",
) : Tuple(Adamantine::Chat::Request, String)
  request_count = transport.requests.size
  app.choose_chat_context_public(context_label)
  app.chat_panel.composer.text = prompt
  app.chat_focus_action.should be_true
  app.send_review_public.should be_true
  review = app.review_lines_public
  transport.requests.size.should eq(request_count)
  app.capture_public(Tui::KeyEvent.new('y')).should be_true
  transport.requests.size.should eq(request_count + 1)
  request = transport.requests.last? || raise "approved navigation Send did not start"
  {request, review}
end

describe "App Chat project-navigation preparation crossover" do
  it "replaces navigation preparation after Explain selection" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "before TARGET after\n")
      app.open_file_public(source).should be_true
      app.select_public(0, 7, 0, 13)

      app.choose_chat_context_public("Project navigation")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::ProjectNavigation)

      app.dispatch_public(":chat.explain_selection")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::Selection)
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::Selection)
      transport.requests.first.context.text.should eq("TARGET")
    end
  end

  it "replaces navigation preparation after the legacy read-tools plus Lua shortcut" do
    with_chat_navigation_app(with_lua: true) do |app, transport, root|
      source = root / "fixture.cr"
      File.write(source, "before TARGET after\n")
      app.open_file_public(source).should be_true
      app.choose_chat_context_public("Project navigation")

      app.choose_chat_context_public("Buffer read tools + Lua…")
      app.context_mode_public.should eq(Adamantine::Chat::ContextMode::BufferTools)
      app.choose_palette_entry_public("Frozen Fixture")
      app.lua_selected_public?.should be_true
      app.chat_panel.composer.text = "Read the active buffer with the selected script."
      app.chat_focus_action.should be_true
      app.send_review_public.should be_true
      app.capture_public(Tui::KeyEvent.new('y')).should be_true

      transport.requests.size.should eq(1)
      transport.requests.first.context.mode.should eq(Adamantine::Chat::ContextMode::BufferTools)
      transport.requests.first.context.lua_script_grant.should_not be_nil
    end
  end
end

describe "App Chat project-navigation receipts" do
  it "reviews root-only navigation with no open editor and permits only metadata navigation" do
    with_chat_navigation_app do |app, transport, root|
      first = root / "navigation-first.cr"
      second = root / "navigation-second.cr"
      File.write(first, "FIRST_SOURCE_MUST_NOT_EXPORT\n")
      File.write(second, "SECOND_SOURCE_MUST_NOT_EXPORT\n")

      app.active_path_public.should be_nil
      request, review = review_and_start_chat_navigation_turn(app, transport,
        "Project navigation", "Find and open navigation-second.cr")

      context = request.context
      context.mode.should eq(Adamantine::Chat::ContextMode::ProjectNavigation)
      context.text.should be_empty
      context.buffer_id.should be_nil
      context.revision.should be_nil
      context.source_path.should be_nil
      context.source_range.should be_nil
      review.should contain("Project access: bounded project-relative paths and live-buffer metadata may be listed/searched")
      review.should contain("Navigation: files may be opened or focused for you; this can change the visible file")
      review.should contain("No proposals, Lua scripts or debugger access are authorized")
      review.gsub(/\s+/, "").should contain("Editor source context: 0 bytes; no new editor text is attached or readable. Reviewed conversation history is still sent.".gsub(/\s+/, ""))
      review.should_not contain("FIRST_SOURCE_MUST_NOT_EXPORT")
      review.should_not contain("SECOND_SOURCE_MUST_NOT_EXPORT")

      session = app.captured_session_public
      definition_names = session.definitions.map(&.name)
      ["editor.find_files", "editor.focus_buffer", "editor.list_buffers", "editor.open_file"].each do |name|
        definition_names.should contain(name)
      end
      # The generic owner-session catalog may include ReadBuffer as an editor
      # routing prerequisite; navigation policy must still deny its execution.
      definition_names.should_not contain("editor.propose_edits")
      definition_names.should_not contain("lua.run_script")
      definition_names.should_not contain("debug.snapshot")
      transport.handles.first.tool_results.should be_empty

      empty = chat_navigation_call(session, "nav-empty-list", "editor.list_buffers")
      empty.status.should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_data(empty)["buffers"].as_a.should be_empty

      found = chat_navigation_call(session, "nav-find", "editor.find_files",
        chat_navigation_args({"query" => "navigation-second"}))
      found.status.should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_data(found)["paths"].as_a.map { |row| row.as_h["path"].as_s }
        .should contain("navigation-second.cr")

      opened_first = chat_navigation_call(session, "nav-open-first", "editor.open_file",
        chat_navigation_args({"path" => "navigation-first.cr"}))
      opened_first.status.should eq(Adamantine::EditorTools::Status::Ok)
      first_canonical = Path.new(File.realpath(first.to_s))
      first_buffer = app.buffer_public(first_canonical)
      app.active_path_public.should eq(first_canonical.to_s)
      opened_second = chat_navigation_call(session, "nav-open-second", "editor.open_file",
        chat_navigation_args({"path" => "navigation-second.cr"}))
      opened_second.status.should eq(Adamantine::EditorTools::Status::Ok)
      app.active_path_public.should eq(File.realpath(second.to_s))

      listed = chat_navigation_call(session, "nav-list-live", "editor.list_buffers")
      listed.status.should eq(Adamantine::EditorTools::Status::Ok)
      rows = chat_navigation_data(listed)["buffers"].as_a.map(&.as_h)
      rows.map { |row| row["path"].as_s }.should contain("navigation-first.cr")
      rows.map { |row| row["path"].as_s }.should contain("navigation-second.cr")
      listed.to_json.should_not contain("FIRST_SOURCE_MUST_NOT_EXPORT")
      listed.to_json.should_not contain("SECOND_SOURCE_MUST_NOT_EXPORT")
      rows.each do |row|
        row.keys.should_not contain("text")
        row.keys.should_not contain("content")
      end

      first_row = rows.find { |row| row["path"].as_s == "navigation-first.cr" }.not_nil!
      content_read = chat_navigation_call(session, "nav-read-denied", "editor.read_buffer",
        chat_navigation_read_args(first_row["buffer_id"].as_s, first_row["revision"].as_s))
      content_read.status.should eq(Adamantine::EditorTools::Status::Denied)
      content_read.data.should be_nil
      focused = chat_navigation_call(session, "nav-focus-first", "editor.focus_buffer",
        chat_navigation_args({
          "buffer_id" => first_row["buffer_id"].as_s,
          "revision"  => first_row["revision"].as_s,
        }))
      focused.status.should eq(Adamantine::EditorTools::Status::Ok)
      app.active_path_public.should eq(first_canonical.to_s)
      app.buffer_public(first_canonical).same?(first_buffer).should be_true
      app.buffer_public(first_canonical).editor.text.should eq("FIRST_SOURCE_MUST_NOT_EXPORT\n")
      transport.handles.first.tool_results.should be_empty
    end
  end

  it "keeps reviewed quoted source in visible history while attaching no new editor context" do
    with_chat_navigation_app do |app, transport, _root|
      source_quote = "HISTORY_SOURCE_QUOTE_SENTINEL"
      prior = start_chat_navigation_turn(app, transport, "None",
        "Discuss this quoted source: #{source_quote}")
      prior.context.mode.should eq(Adamantine::Chat::ContextMode::None)
      prior.context.text.should be_empty

      transport.emit(0, Adamantine::Chat::Event.delta("The quoted source says #{source_quote}."))
      transport.emit(0, Adamantine::Chat::Event.complete)
      app.capture_public(Tui::WakeupEvent.new).should be_true
      app.chat_frontend.messages.map(&.text).should eq([
        "Discuss this quoted source: #{source_quote}",
        "The quoted source says #{source_quote}.",
      ])

      request, review = review_and_start_chat_navigation_turn(app, transport,
        "Project navigation", "Find a file without sending editor text")
      context = request.context
      context.mode.should eq(Adamantine::Chat::ContextMode::ProjectNavigation)
      context.text.should be_empty
      context.source_path.should be_nil
      request.history.map(&.role).should eq([
        Adamantine::Chat::Role::User,
        Adamantine::Chat::Role::Assistant,
      ])
      request.history.map(&.text).should eq([
        "Discuss this quoted source: #{source_quote}",
        "The quoted source says #{source_quote}.",
      ])
      review.gsub(/\s+/, "").should contain("Editor source context: 0 bytes; no new editor text is attached or readable. Reviewed conversation history is still sent.".gsub(/\s+/, ""))
      review.should contain("Previous User message 1:")
      review.should contain("Previous Assistant message 2:")
      review.should contain(source_quote)
    end
  end

  it "denies forged content reads in both the Frontend guard and the approved owner session" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "secret.cr"
      File.write(source, "PRIVATE_SOURCE_SENTINEL\n")
      app.open_file_public(source).should be_true
      request = start_chat_navigation_turn(app, transport)
      request.context.text.should be_empty
      request.context.buffer_id.should be_nil
      request.context.revision.should be_nil
      request.context.source_path.should be_nil

      forged = chat_navigation_read_args("forged-buffer-id", "forged-revision")
      transport.emit(0, Adamantine::Chat::Event.tool_request("frontend-forged-read",
        chat_navigation_request_json("frontend-forged-read", "editor.read_buffer", forged)))
      app.capture_public(Tui::WakeupEvent.new).should be_true
      frontend_result = chat_navigation_status_json(transport.handles.first)
      frontend_result["status"].as_s.should eq("denied")
      frontend_result["data"].raw.should be_nil

      backend_result = chat_navigation_call(app.captured_session_public,
        "backend-forged-read", "editor.read_buffer", forged)
      backend_result.status.should eq(Adamantine::EditorTools::Status::Denied)
      backend_result.data.should be_nil
      backend_result.to_json.should_not contain("PRIVATE_SOURCE_SENTINEL")
    end
  end

  it "freezes a separately reviewed read to the exact buffer across navigation and treats selection as informational" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "reviewed.cr"
      other = root / "other.cr"
      original_disk = "selection is informational\nread this different row\n"
      File.write(source, original_disk)
      File.write(other, "other buffer secret\n")
      app.open_file_public(source).should be_true
      frozen_buffer = app.buffer_public(source)
      frozen_buffer.editor.insert_text("UNSAVED-")
      app.select_public(0, 0, 0, 5)

      request, review = review_and_start_chat_navigation_turn(app, transport,
        "Project navigation + read", "Read the approved file after locating a path")
      context = request.context
      context.mode.should eq(Adamantine::Chat::ContextMode::ProjectNavigationRead)
      context.text.should be_empty
      context.source_path.should eq("reviewed.cr")
      context.buffer_id.should_not be_nil
      context.revision.should_not be_nil
      context.source_range.should_not be_nil
      review.should contain("Project access: bounded project-relative paths and live-buffer metadata may be listed/searched")
      review.should contain("Navigation: files may be opened or focused for you; this can change the visible file")
      review.should contain("No proposals, Lua scripts or debugger access are authorized")
      review.should contain("Initial editor context: 0 bytes (no source preview)")
      review.should contain("Separately reviewed read scope: exact buffer reviewed.cr (unsaved buffer)")
      compact_review = review.gsub(/\s+/, "")
      compact_review.should contain("ID#{context.buffer_id}")
      compact_review.should contain("revision#{context.revision}")
      review.should contain("Informational editor selection; access scope: whole exact buffer")
      review.should contain("never retargets the read grant")
      review.should_not contain("UNSAVED-")
      review.should_not contain("read this different row")
      transport.handles.first.tool_results.should be_empty

      session = app.captured_session_public
      names = session.definitions.map(&.name)
      names.should contain("editor.read_buffer")
      names.should_not contain("editor.propose_edits")
      names.should_not contain("lua.run_script")
      names.should_not contain("debug.snapshot")

      source_id = context.buffer_id.not_nil!
      source_revision = context.revision.not_nil!
      wrong_id = chat_navigation_call(session, "read-wrong-buffer", "editor.read_buffer",
        chat_navigation_read_args("another-buffer", source_revision))
      wrong_id.status.should eq(Adamantine::EditorTools::Status::Denied)
      wrong_revision = chat_navigation_call(session, "read-wrong-revision", "editor.read_buffer",
        chat_navigation_read_args(source_id, "another-revision"))
      wrong_revision.status.should eq(Adamantine::EditorTools::Status::Denied)

      proposal_args = JSON.parse({
        "buffer_id" => source_id,
        "revision"  => source_revision,
        "edits"     => [{
          "start_line"   => 1,
          "start_column" => 0,
          "end_line"     => 1,
          "end_column"   => 0,
          "new_text"     => "unauthorized",
        }],
      }.to_json).as_h
      proposal = chat_navigation_call(session, "proposal-denied", "editor.propose_edits",
        proposal_args)
      proposal.status.should eq(Adamantine::EditorTools::Status::Denied)
      proposal.data.should be_nil
      lua = chat_navigation_call(session, "lua-denied", "lua.run_script",
        chat_navigation_args({"script_id" => "unreviewed-script"}))
      lua.status.should eq(Adamantine::EditorTools::Status::Denied)
      lua.data.should be_nil
      debug = chat_navigation_call(session, "debug-denied", "debug.snapshot",
        chat_navigation_args({"limit" => 1}))
      debug.status.should eq(Adamantine::EditorTools::Status::Denied)
      debug.data.should be_nil

      opened = chat_navigation_call(session, "open-other", "editor.open_file",
        chat_navigation_args({"path" => "other.cr"}))
      opened.status.should eq(Adamantine::EditorTools::Status::Ok)
      app.active_path_public.should eq(File.realpath(other.to_s))
      app.buffer_public(source).same?(frozen_buffer).should be_true
      app.buffer_public(source).editor.text.should eq("UNSAVED-#{original_disk}")
      File.read(source).should eq(original_disk)
      app.buffer_public(source).editor.modified?.should be_true

      listed = chat_navigation_call(session, "read-list-buffers", "editor.list_buffers")
      listed.status.should eq(Adamantine::EditorTools::Status::Ok)
      rows = chat_navigation_data(listed)["buffers"].as_a.map(&.as_h)
      other_row = rows.find { |row| row["path"].as_s == "other.cr" }.not_nil!
      focus = chat_navigation_call(session, "focus-other", "editor.focus_buffer",
        chat_navigation_args({
          "buffer_id" => other_row["buffer_id"].as_s,
          "revision"  => other_row["revision"].as_s,
        }))
      focus.status.should eq(Adamantine::EditorTools::Status::Ok)
      app.active_path_public.should eq(File.realpath(other.to_s))

      other_read = chat_navigation_call(session, "read-unapproved-other", "editor.read_buffer",
        chat_navigation_read_args(other_row["buffer_id"].as_s, other_row["revision"].as_s))
      other_read.status.should eq(Adamantine::EditorTools::Status::Denied)
      frozen_read = chat_navigation_call(session, "read-frozen-row-two", "editor.read_buffer",
        chat_navigation_read_args(source_id, source_revision, start_line: 2, line_count: 1))
      frozen_read.status.should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_data(frozen_read)["lines"].as_a.first.as_h["text"].as_s
        .should eq("read this different row")
      app.active_path_public.should eq(File.realpath(other.to_s))
      app.buffer_public(source).same?(frozen_buffer).should be_true
      app.buffer_public(source).editor.modified?.should be_true
      File.read(source).should eq(original_disk)
    end
  end

  it "allows authorized metadata and exact reads behind a modal but makes open and focus Busy without dismissing it" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "modal-source.cr"
      other = root / "modal-other.cr"
      File.write(source, "readable while settings is open\n")
      File.write(other, "other\n")
      app.open_file_public(source).should be_true
      app.open_file_public(other).should be_true
      app.open_file_public(source).should be_true
      request = start_chat_navigation_turn(app, transport, "Project navigation + read")
      session = app.captured_session_public
      context = request.context
      source_id = context.buffer_id.not_nil!
      source_revision = context.revision.not_nil!

      app.open_settings_public
      app.input_mode_public.should eq("Settings")
      app.active_path_public.should eq(source.to_s)
      list = chat_navigation_call(session, "metadata-under-modal", "editor.list_buffers")
      list.status.should eq(Adamantine::EditorTools::Status::Ok)
      rows = chat_navigation_data(list)["buffers"].as_a.map(&.as_h)
      other_row = rows.find { |row| row["path"].as_s == "modal-other.cr" }.not_nil!
      read = chat_navigation_call(session, "read-under-modal", "editor.read_buffer",
        chat_navigation_read_args(source_id, source_revision))
      read.status.should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_data(read)["lines"].as_a.first.as_h["text"].as_s
        .should eq("readable while settings is open")

      focus = chat_navigation_call(session, "focus-under-modal", "editor.focus_buffer",
        chat_navigation_args({
          "buffer_id" => other_row["buffer_id"].as_s,
          "revision"  => other_row["revision"].as_s,
        }))
      focus.status.should eq(Adamantine::EditorTools::Status::Busy)
      opened = chat_navigation_call(session, "open-under-modal", "editor.open_file",
        chat_navigation_args({"path" => "modal-other.cr"}))
      opened.status.should eq(Adamantine::EditorTools::Status::Busy)
      app.input_mode_public.should eq("Settings")
      app.active_path_public.should eq(source.to_s)
    end
  end

  it "revokes the frozen read receipt after source edit and undo ABA" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "aba.cr"
      File.write(source, "same content before and after\n")
      app.open_file_public(source).should be_true
      request = start_chat_navigation_turn(app, transport, "Project navigation + read")
      context = request.context
      session = app.captured_session_public
      read_args = chat_navigation_read_args(context.buffer_id.not_nil!, context.revision.not_nil!)
      chat_navigation_call(session, "read-before-aba", "editor.read_buffer", read_args)
        .status.should eq(Adamantine::EditorTools::Status::Ok)

      buffer = app.buffer_public(source)
      before = buffer.editor.text
      buffer.editor.insert_text("temporary edit")
      buffer.editor.undo.should be_true
      buffer.editor.text.should eq(before)
      stale = chat_navigation_call(session, "read-after-aba", "editor.read_buffer", read_args)
      stale.status.should eq(Adamantine::EditorTools::Status::Stale)
      stale.data.should be_nil
    end
  end

  it "does not revive a frozen read after closing and reopening the same path" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "reopened-navigation.cr"
      File.write(source, "same path, different open buffer identity\n")
      app.open_file_public(source).should be_true
      request = start_chat_navigation_turn(app, transport, "Project navigation + read")
      context = request.context
      session = app.captured_session_public
      old_id = context.buffer_id.not_nil!
      old_revision = context.revision.not_nil!

      app.close_file_public(source)
      app.open_file_public(source).should be_true
      replacement = chat_navigation_call(session, "list-after-reopen", "editor.list_buffers")
      replacement.status.should eq(Adamantine::EditorTools::Status::Stale)
      app.buffer_paths_public.should eq([source.to_s])
      read = chat_navigation_call(session, "read-old-open-token", "editor.read_buffer",
        chat_navigation_read_args(old_id, old_revision))
      read.status.should eq(Adamantine::EditorTools::Status::Stale)
    end
  end

  it "retires retained approved sessions on cancellation, new conversation, provider replacement, and root A-B-A" do
    with_chat_navigation_app do |app, transport, root|
      source = root / "lifetime.cr"
      File.write(source, "lifetime\n")
      app.open_file_public(source).should be_true
      cancelled_request = start_chat_navigation_turn(app, transport, "Project navigation + read")
      cancelled_context = cancelled_request.context
      session = app.captured_session_public
      cancelled_read_args = chat_navigation_read_args(
        cancelled_context.buffer_id.not_nil!, cancelled_context.revision.not_nil!)
      chat_navigation_call(session, "life-before", "editor.list_buffers").status
        .should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_call(session, "life-read-before-cancel", "editor.read_buffer",
        cancelled_read_args).status.should eq(Adamantine::EditorTools::Status::Ok)
      app.cancel_chat_public.should be_true
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-after-cancel", "editor.list_buffers"))
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-read-after-cancel", "editor.read_buffer", cancelled_read_args))

      start_chat_navigation_turn(app, transport)
      session = app.captured_session_public
      app.new_conversation_public
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-after-new-conversation", "editor.list_buffers"))

      start_chat_navigation_turn(app, transport)
      session = app.captured_session_public
      app.replace_provider_public
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-after-provider-change", "editor.list_buffers"))

      root_b = root / "project-b"
      Dir.mkdir_p(root_b)
      root_request = start_chat_navigation_turn(app, transport, "Project navigation + read")
      root_context = root_request.context
      session = app.captured_session_public
      root_read_args = chat_navigation_read_args(
        root_context.buffer_id.not_nil!, root_context.revision.not_nil!)
      chat_navigation_call(session, "life-before-root-aba", "editor.list_buffers").status
        .should eq(Adamantine::EditorTools::Status::Ok)
      chat_navigation_call(session, "life-read-before-root-aba", "editor.read_buffer",
        root_read_args).status.should eq(Adamantine::EditorTools::Status::Ok)
      app.run_command_public("cd #{root_b}")
      app.project_root_public.should eq(File.realpath(root_b.to_s))
      app.run_command_public("cd #{root}")
      app.project_root_public.should eq(File.realpath(root.to_s))
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-after-root-aba", "editor.list_buffers"))
      expect_chat_navigation_refusal(chat_navigation_call(session,
        "life-read-after-root-aba", "editor.read_buffer", root_read_args))
    end
  end

  it "revokes a yielding open when the reviewed turn is cancelled before commit" do
    with_chat_navigation_app do |app, transport, root|
      large = root / "yielding-open.cr"
      File.write(large, "a" * (Adamantine::FileRevision::DEFAULT_CHUNK_SIZE * 3 + 1))
      start_chat_navigation_turn(app, transport)
      session = app.captured_session_public
      cancelled = false
      spawn do
        Fiber.yield
        cancelled = app.cancel_chat_public
      end

      result = chat_navigation_call(session, "cancel-yielding-open", "editor.open_file",
        chat_navigation_args({"path" => "yielding-open.cr"}))
      cancelled.should be_true
      result.ok?.should be_false
      app.buffer_paths_public.should be_empty
      app.tab_paths_public.should eq([[] of String])
    end
  end

  it "denies traversal and symlink-leaf navigation without opening an outside file" do
    with_chat_navigation_app do |app, transport, root|
      link = root / "outside-link.cr"
      File.symlink("/etc/passwd", link.to_s)
      start_chat_navigation_turn(app, transport)
      session = app.captured_session_public

      traversal = chat_navigation_call(session, "nav-traversal", "editor.open_file",
        chat_navigation_args({"path" => "../outside-navigation.cr"}))
      traversal.status.should eq(Adamantine::EditorTools::Status::Denied)
      symlink = chat_navigation_call(session, "nav-symlink", "editor.open_file",
        chat_navigation_args({"path" => "outside-link.cr"}))
      symlink.status.should eq(Adamantine::EditorTools::Status::Denied)
      app.buffer_paths_public.should be_empty
      app.active_path_public.should be_nil
    end
  end
end
