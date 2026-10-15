require "spec"
require "file_utils"
require "crystal_tui"

require "../src/adamantine/app"

class TestApp < Adamantine::App
  def open_command_palette_public
    on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
    on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
  end

  def command_open? : Bool
    @command_palette.open
  end

  def command_palette_open? : Bool
    @command_palette.open
  end

  def command_input_text : String
    @command_palette.input
  end

  def search_open? : Bool
    @search.open
  end

  def settings_open? : Bool
    @settings.open
  end

  def settings_selected_index : Int32
    @settings.selected_index
  end

  def context_menu_open? : Bool
    @context_menu.open
  end

  def context_menu_title : String
    @context_menu.title
  end

  def lsp_popup_open? : Bool
    @lsp_popup.open
  end

  def open_fake_lsp_popup : Nil
    open_lsp_popup("Popup", ["line"])
  end

  def open_settings_dialog_public : Nil
    open_settings_dialog
  end

  def key_bindings : Adamantine::KeyConfig::ActionMap
    @key_bindings
  end

  def set_key_bindings(bindings : Adamantine::KeyConfig::ActionMap) : Nil
    @key_bindings = bindings
  end

  def command_last_escape_ms=(value : Int64) : Int64
    @command_palette.last_escape_ms = value
  end

  def open_context_menu_public : Nil
    open_context_menu(
      "Test",
      [Adamantine::LspContextAction.new("noop", "n", -> { nil })]
    )
  end

  def open_context_menu_public_with_multiple_actions : Nil
    open_context_menu(
      "Test",
      [
        Adamantine::LspContextAction.new("first", "n", -> { nil }),
        Adamantine::LspContextAction.new("second", "m", -> { nil }),
      ]
    )
  end

  def close_context_menu_public : Nil
    close_context_menu
  end

  def close_lsp_popup_public : Nil
    close_lsp_popup
  end

  def context_menu_index : Int32
    @context_menu.index
  end

  def open_lsp_popup_public : Nil
    open_lsp_popup("LSP", ["line"])
  end

  def close_lsp_popup_public : Nil
    close_lsp_popup
  end

  def close_settings_dialog_public : Nil
    close_settings_dialog
  end

  def input_mode_stack_snapshot : Array(Adamantine::App::InputMode)
    super()
  end

  def modal_route_labels : Array(String)
    key_mode_route_labels
  end

  def global_route_labels : Array(String)
    global_key_route_labels
  end

  def open_file_public(path : String | Path, line : Int32? = nil, col : Int32? = nil)
    open_file(Path.new(path), line, col)
  end

  def focus_tree_public : Nil
    @file_panel.focus
  end

  def focus_editor_public : Nil
    current_editor.try(&.focus)
  end

  def editor_public : Adamantine::EditingTextEditor
    current_editor.as(Adamantine::EditingTextEditor)
  end

  def layout_public : Nil
    mount_headless(100, 30)
    render(Tui::Buffer.new(100, 30), Tui::Rect.new(0, 0, 100, 30))
  end

  def dispatch_public(event : Tui::Event) : Bool
    handle_event(event)
  end
end

class FailingOverlayApp < TestApp
  def fail_next_overlay!
    @fail_next_overlay = true
  end

  private def open_overlay(current : Tui::OverlayRenderer?, renderer : Tui::OverlayRenderer) : Tui::OverlayRenderer
    return super(current, renderer) unless @fail_next_overlay

    @fail_next_overlay = false
    raise "forced overlay failure"
  end
end

def with_temp_workspace(prefix : String = "editor-input-router-spec", &)
  tmp_dir = Path.new(Dir.tempdir, "#{prefix}-#{Random::Secure.hex(8)}")
  Dir.mkdir_p(tmp_dir)

  yield tmp_dir
ensure
  FileUtils.rm_rf(tmp_dir) if tmp_dir
end

describe Adamantine::App do
  it "opens the discovery command palette with F1 and closes it with Escape" do
    with_temp_workspace do |tmp_dir|
      config = tmp_dir / "config.json"
      File.write(config, "{}")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "", keymap_path: config.to_s, session_enabled: false)
      app.on_capture(Tui::KeyEvent.new(Tui::Key::F1)).should be_true
      app.command_palette_open?.should be_true
      app.command_input_text.should eq("")
      app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.command_palette_open?.should be_false
    ensure
      app.try(&.quit(force: true))
    end
  end

  it "routes mapped global actions to app handlers" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      # F10 is an admitted debugger step action; use an explicit test-local
      # Settings binding instead of assuming it is globally reserved.
      bindings = app.key_bindings.dup
      bindings["app.settings"] = ["x"]
      app.set_key_bindings(bindings)
      handled = app.on_capture(Tui::KeyEvent.new('x'))
      raise "app action should be handled" unless handled
      raise "settings should open" unless app.settings_open?
    end
  end

  it "has a stable modal route order contract" do
    expected = [
      "chat_proposal_discovery_guard",
      "command_palette_active",
      "quick_open_active",
      "problems_active",
      "quick_open_open",
      "problems_open",
      "command_palette_open",
      "search_panel_active",
      "settings_active",
      "context_menu_active",
      "lsp_popup_active",
      "template_fields_active",
      "global_fallback",
    ]

    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      raise "modal route order mismatch" unless app.modal_route_labels == expected
    end
  end

  it "has a stable global key route order contract" do
    expected = [
      "chat.focus",
      "chat.toggle_view",
      "chat.toggle_panel",
      "chat.new_conversation",
      "chat.cancel",
      "chat.send",
      "chat.newline",
      "chat.context",
      "chat.settings",
      "app.open_file_tree",
      "app.next_tab",
      "app.previous_tab",
      "app.goto_tab_1",
      "app.goto_tab_2",
      "app.goto_tab_3",
      "app.goto_tab_4",
      "app.goto_tab_5",
      "app.goto_tab_6",
      "app.goto_tab_7",
      "app.goto_tab_8",
      "app.goto_tab_9",
      "app.quick_actions",
      "app.indent",
      "app.dedent",
      "lsp.goto_definition",
      "lsp.hover",
      "lsp.references",
      "lsp.signature",
      "lsp.context_menu",
      "debug.start_continue",
      "debug.stop",
      "debug.pause",
      "debug.toggle_breakpoint",
      "debug.step_over",
      "debug.step_into",
      "debug.step_out",
      "debug.focus_panel",
      "debug.add_watch",
      "lsp.problems_next",
      "lsp.problems_previous",
      "app.settings",
      "app.save",
      "app.review_external",
      "app.copy",
      "app.cut",
      "app.paste",
      "app.undo",
      "app.redo",
      "app.find",
      "app.find_in_project",
      "app.close_tab",
      "app.split_right",
      "app.focus_next_group",
      "app.close_split",
      "lsp.status",
      "lsp.toggle_fold",
      "app.focus_tree",
      "app.focus_editor",
      "app.refresh_tree",
      "app.reload_theme",
      "app.help",
      "app.quit",
      "app.jump_back",
      "app.jump_forward",
    ]

    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      raise "global route order mismatch" unless app.global_route_labels == expected
    end
  end

  it "keeps command palette active while typing" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_command_palette_public

      raise "command palette should be open" unless app.command_open?
      handled = app.on_capture(Tui::KeyEvent.new('f'))
      raise "command palette input should be handled" unless handled
      raise "command palette should stay open" unless app.command_open?
      raise "character should go into palette input" unless app.command_input_text == ":f"
    end
  end

  it "handles settings-specific keys before global bindings" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      bindings = app.key_bindings.dup
      bindings["app.settings"] = ["x"]
      app.set_key_bindings(bindings)
      app.on_capture(Tui::KeyEvent.new('x'))
      raise "settings should be open" unless app.settings_open?

      handled = app.on_capture(Tui::KeyEvent.new('j'))
      raise "settings navigation should be handled" unless handled
      raise "settings selection should move down" unless app.settings_selected_index == 1
    end
  end

  it "keeps mouse clicks from reaching the editor while Settings is open" do
    with_temp_workspace do |tmp_dir|
      source = tmp_dir / "mouse-target.cr"
      File.write(source, "0123456789\n")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_file_public(source)
      app.layout_public
      editor = app.editor_public
      editor.show_line_numbers = false
      editor.show_fold_gutter = false
      editor.show_scrollbar = false
      editor.focus

      click_x = editor.rect.x + 6
      click_y = editor.rect.y
      app.dispatch_public(Tui::MouseEvent.new(click_x, click_y)).should be_true
      editor.cursor_col.should eq(6)

      overlays_before = Tui.overlays.size
      original_text = editor.text
      editor.set_cursor(0, 0)
      app.open_settings_dialog_public
      Tui.overlays.size.should eq(overlays_before + 1)
      app.dispatch_public(Tui::MouseEvent.new(click_x + 2, click_y)).should be_true
      editor.cursor_col.should eq(0)
      editor.text.should eq(original_text)
      app.settings_open?.should be_true
      app.close_settings_dialog_public
      Tui.overlays.size.should eq(overlays_before)
    ensure
      app.try(&.close_settings_dialog_public)
      app.try(&.quit(force: true))
    end
  end

  it "keeps mouse clicks from reaching the editor while a generic LSP popup is open" do
    with_temp_workspace do |tmp_dir|
      source = tmp_dir / "mouse-target.cr"
      File.write(source, "0123456789\n")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_file_public(source)
      app.layout_public
      editor = app.editor_public
      editor.show_line_numbers = false
      editor.show_fold_gutter = false
      editor.show_scrollbar = false
      editor.focus

      click_x = editor.rect.x + 6
      click_y = editor.rect.y
      app.dispatch_public(Tui::MouseEvent.new(click_x, click_y)).should be_true
      editor.cursor_col.should eq(6)

      overlays_before = Tui.overlays.size
      original_text = editor.text
      editor.set_cursor(0, 0)
      app.open_fake_lsp_popup
      Tui.overlays.size.should eq(overlays_before + 1)
      app.dispatch_public(Tui::MouseEvent.new(click_x + 2, click_y)).should be_true
      editor.cursor_col.should eq(0)
      editor.text.should eq(original_text)
      app.lsp_popup_open?.should be_true
      app.close_lsp_popup_public
      Tui.overlays.size.should eq(overlays_before)
    ensure
      app.try(&.close_lsp_popup_public)
      app.try(&.quit(force: true))
    end
  end

  it "opens quick actions and closes it with escape" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      handled_open = app.on_capture(Tui::KeyEvent.new(Tui::Key::Enter, Tui::Modifiers::Shift))
      raise "quick actions should be handled" unless handled_open
      raise "context menu should be open" unless app.context_menu_open?
      raise "quick actions title expected" unless app.context_menu_title == "Quick Actions"

      handled_close = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
      raise "close context key should be handled" unless handled_close
      raise "context menu should close" if app.context_menu_open?
    end
  end

  it "keeps command palette above global handlers" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_command_palette_public
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F10))

      raise "command palette input should be handled" unless handled
      raise "command palette must stay open" unless app.command_palette_open?
      raise "settings must stay closed while palette is active" if app.settings_open?
    end
  end

  it "routes context menu actions before global handlers" do
    with_temp_workspace do |tmp_dir|
      config = tmp_dir / "config.json"
      File.write(config, "{}")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "", keymap_path: config.to_s,
        session_enabled: false, recovery_root: tmp_dir / "recovery")
      file = Path.new(tmp_dir, "searchable.cr")
      File.write(file, "searchable\n")
      app.open_file_public(file)
      app.on_capture(Tui::KeyEvent.new(Tui::Key::Enter, Tui::Modifiers::Shift))

      raise "context menu should be open" unless app.context_menu_open?

      handled = app.on_capture(Tui::KeyEvent.new('1'))
      raise "context menu numeric action should be handled" unless handled
      raise "context menu should close after menu action" if app.context_menu_open?
      raise "context action should open search panel" unless app.search_open?
    end
  end

  it "routes popup close action before global handlers" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_fake_lsp_popup

      raise "lsp popup should be open" unless app.lsp_popup_open?
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))

      raise "escape should be handled by popup" unless handled
      raise "popup should close" if app.lsp_popup_open?
    end
  end

  it "prefers the app action when keys conflict and the editor is not focused" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      bindings = app.key_bindings
      bindings["app.quick_actions"] = ["f12"]
      bindings["lsp.goto_definition"] = ["f12"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F12))
      raise "f12 should be handled" unless handled
      raise "app action should win without editor focus" unless app.context_menu_open?
      raise "wrong context menu title" unless app.context_menu_title == "Quick Actions"
    end
  end

  it "prefers the editor action when the same key is bound globally and the editor is focused" do
    with_temp_workspace do |tmp_dir|
      file = tmp_dir / "sample.cr"
      File.write(file, "alpha\n")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_file_public(file)
      app.focus_editor_public

      bindings = app.key_bindings
      bindings["app.quick_actions"] = ["f12"]
      bindings["lsp.goto_definition"] = ["f12"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F12))
      raise "f12 should be handled" unless handled
      raise "editor action should win over the app binding" if app.context_menu_open?
    end
  end

  it "prefers the app action when the tree is focused and the same key is bound to an editor action" do
    with_temp_workspace do |tmp_dir|
      file = tmp_dir / "sample.cr"
      File.write(file, "alpha\n")
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_file_public(file)
      app.focus_tree_public

      bindings = app.key_bindings
      bindings["app.quick_actions"] = ["f12"]
      bindings["lsp.goto_definition"] = ["f12"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F12))
      raise "f12 should be handled" unless handled
      raise "tree focus should use the app action" unless app.context_menu_open?
      raise "wrong context menu title" unless app.context_menu_title == "Quick Actions"
    end
  end

  it "prefers command palette key over settings when they collide" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      bindings = app.key_bindings
      bindings["app.command_palette"] = ["f10"]
      bindings["app.settings"] = ["f10"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F10))
      raise "command palette trigger should be handled" unless handled
      raise "command palette should be open" unless app.command_open?
      raise "settings should not open on palette collision" if app.settings_open?
      raise "command palette mode should be active" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::CommandPalette]
    end
  end

  it "routes context menu over settings when both are active and keys collide" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_settings_dialog_public
      raise "settings should be open" unless app.settings_open?
      app.open_context_menu_public_with_multiple_actions
      raise "context menu should be open" unless app.context_menu_open?

      settings_before = app.settings_selected_index
      menu_before = app.context_menu_index
      handled = app.on_capture(Tui::KeyEvent.new('j'))
      raise "context-menu route should handle j" unless handled
      raise "context index should move" unless app.context_menu_index != menu_before
      raise "settings selection must stay unchanged while context menu is active" unless app.settings_selected_index == settings_before
    end
  end

  it "keeps settings route above global actions on binding collision" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      bindings = app.key_bindings.dup
      bindings["app.settings"] = ["z"]
      app.set_key_bindings(bindings)
      app.on_capture(Tui::KeyEvent.new('z'))
      raise "settings should be open" unless app.settings_open?
      bindings = app.key_bindings
      bindings["app.menu_down"] = ["x"]
      bindings["app.save"] = ["x"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new('x'))
      raise "menu down binding should be handled in settings mode" unless handled
      raise "settings selection should move by settings handler" unless app.settings_selected_index == 1
    end
  end

  it "keeps context-menu route above global actions on binding collision" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_context_menu_public
      raise "context menu should be open" unless app.context_menu_open?
      bindings = app.key_bindings
      bindings["app.menu_select"] = ["enter"]
      bindings["app.quick_actions"] = ["enter"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Enter))
      raise "menu select binding should be handled by context menu route" unless handled
      raise "context menu should close after selection" if app.context_menu_open?
    end
  end

  it "keeps popup-close route above global actions on binding collision" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_fake_lsp_popup
      raise "lsp popup should be open" unless app.lsp_popup_open?
      bindings = app.key_bindings
      bindings["lsp.popup_close"] = ["f7"]
      bindings["lsp.goto_definition"] = ["f7"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F7))
      raise "popup close binding should be handled" unless handled
      raise "lsp popup should close" if app.lsp_popup_open?
    end
  end

  it "keeps physical popup recovery keys after popup-close is unbound" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      bindings = app.key_bindings
      bindings["lsp.popup_close"] = [] of String
      app.set_key_bindings(bindings)

      app.open_fake_lsp_popup
      app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape)).should be_true
      app.lsp_popup_open?.should be_false

      app.open_fake_lsp_popup
      app.on_capture(Tui::KeyEvent.new(Tui::Key::Enter)).should be_true
      app.lsp_popup_open?.should be_false
    end
  end

  it "closes every prior modal and opens command palette on collision" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")

      app.open_settings_dialog_public
      app.open_fake_lsp_popup
      raise "settings and popup should be open before collision" unless app.settings_open? && app.lsp_popup_open?

      bindings = app.key_bindings
      bindings["app.command_palette"] = ["f10"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F10))
      raise "palette key should be handled" unless handled
      raise "command palette should open" unless app.command_open?
      raise "command palette should be modal priority" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::CommandPalette]

      raise "settings should close after palette override" if app.settings_open?
      raise "lsp popup should close after palette override" if app.lsp_popup_open?

      app.command_last_escape_ms = Time.utc.to_unix_ms - 100
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
      raise "escape should close command palette" unless handled
      raise "command palette should close after escape" if app.command_open?
      raise "modes should fully clear after palette close" unless app.input_mode_stack_snapshot.empty?
    end
  end

  it "overrides settings/context menu/lsp popup with command palette" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")

      app.open_settings_dialog_public
      app.open_context_menu_public_with_multiple_actions
      raise "settings and context menu should be open before collision" unless app.settings_open? && app.context_menu_open?
      app.open_fake_lsp_popup
      raise "settings and popup should be open before collision" unless app.settings_open? && app.lsp_popup_open?
      raise "context menu should close when popup opens" if app.context_menu_open?

      bindings = app.key_bindings
      bindings["app.command_palette"] = ["f10"]
      app.set_key_bindings(bindings)

      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::F10))
      raise "palette key should be handled" unless handled
      raise "command palette should open" unless app.command_open?
      raise "settings should close after palette override" if app.settings_open?
      raise "context menu should close after palette override" if app.context_menu_open?
      raise "lsp popup should close after palette override" if app.lsp_popup_open?
      raise "palette should take full mode precedence" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::CommandPalette]

      app.command_last_escape_ms = Time.utc.to_unix_ms - 100
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
      raise "escape should close command palette" unless handled
      raise "command palette should close after escape" if app.command_open?
      raise "mode stack should clear after command palette close" unless app.input_mode_stack_snapshot.empty?
    end
  end

  it "opens command palette on double escape within configured window" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.command_last_escape_ms = Time.utc.to_unix_ms - 100
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
      raise "double escape should be handled" unless handled
      raise "command palette should open" unless app.command_open?
    end
  end

  it "keeps command palette closed when escape gap is too long" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.command_last_escape_ms = Time.utc.to_unix_ms - 1000
      handled = app.on_capture(Tui::KeyEvent.new(Tui::Key::Escape))
      raise "single or stale escape should not open palette" if app.command_open?
      raise "stale escape should be forwarded" if handled
    end
  end

  it "does not leak input mode if modal overlay fails to mount" do
    with_temp_workspace do |tmp_dir|
      app = FailingOverlayApp.new(project_root: tmp_dir, lsp_command: "")
      app.fail_next_overlay!
      bindings = app.key_bindings.dup
      bindings["app.settings"] = ["x"]
      app.set_key_bindings(bindings)

      raised = false
      begin
        app.on_capture(Tui::KeyEvent.new('x'))
      rescue
        raised = true
      end
      raise "opening settings should fail" unless raised
      raise "settings should remain closed" if app.settings_open?
      raise "settings mode should not leak" unless app.input_mode_stack_snapshot.empty?
    end
  end

  it "restores previous mode after nested overlay close" do
    with_temp_workspace do |tmp_dir|
      app = TestApp.new(project_root: tmp_dir, lsp_command: "")
      app.open_settings_dialog_public
      raise "settings should be active mode" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::Settings]

      app.open_context_menu_public
      raise "context menu should be nested on settings mode" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::Settings, Adamantine::App::InputMode::ContextMenu]

      app.close_context_menu_public
      raise "settings should be restored after context close" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::Settings]

      app.open_lsp_popup_public
      raise "lsp popup should be nested on settings mode" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::Settings, Adamantine::App::InputMode::LspPopup]

      app.close_lsp_popup_public
      raise "settings should still be active after popup close" unless app.input_mode_stack_snapshot == [Adamantine::App::InputMode::Settings]

      app.close_settings_dialog_public
      raise "input modes should clear after settings close" unless app.input_mode_stack_snapshot.empty?
    end
  end
end
