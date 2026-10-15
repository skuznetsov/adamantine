#!/usr/bin/env ruby
require "digest"
require "fileutils"
require "json"
require "io/console"
require "pty"
require "socket"
require "tmpdir"
require "timeout"
require_relative "lib/pty_screen"

binary = ARGV.fetch(0) do
  abort "usage: ruby scripts/smoke_chat_navigation.rb EDITOR_BIN [TIMEOUT_SECONDS]"
end
binary = File.realpath(binary)
abort "editor binary is not executable" unless File.file?(binary) && File.executable?(binary)
timeout_seconds = Float(ARGV[1] || "60")
abort "timeout must be between 15 and 180 seconds" unless timeout_seconds.between?(15.0, 180.0)

WIDTH = 112
HEIGHT = 30
F1 = "\eOP".freeze
ENTER = "\e[13u".freeze
DOWN = "\e[B".freeze
FIXTURE_KEY = "synthetic-chat-navigation-fixture-key-not-a-credential".freeze
KEY_ENV = "ADAMANTINE_CHAT_NAVIGATION_FIXTURE_KEY".freeze
NAV_PROMPT = "CHAT_NAVIGATION_ONLY_FIXTURE".freeze
READ_PROMPT = "CHAT_NAVIGATION_READ_FIXTURE".freeze
DISK_CHOSEN = "DISK_CHOSEN_FILE_SENTINEL".freeze
UNSAVED_CHOSEN = "UNSAVED_BUFFER_SENTINEL".freeze
OTHER_FILE = "UNAPPROVED_OTHER_FILE_SENTINEL".freeze

def assert(condition, message)
  raise message unless condition
end

def key(writer, sequence)
  writer.write(sequence)
  writer.flush
end

def type_text(writer, text)
  text.each_codepoint { |codepoint| key(writer, "\e[#{codepoint}u") }
end

def rows(state)
  state[:mutex].synchronize do
    raise "PTY output drain failed: #{state[:screen_error]}" if state[:screen_error]
    state[:screen].rows
  end
end

def screen_text(state)
  rows(state).join("\n")
end

def diagnostic_screen(state)
  screen_text(state).gsub(FIXTURE_KEY, "[redacted fixture key]")
end

def screen_has?(state, fragment)
  rows(state).any? { |row| row.include?(fragment) }
end

def review_panel_text(snapshot)
  lines = snapshot.lines
  top_index = lines.index { |line| line.include?("┌Review Chat send") } ||
    raise("current screen omitted the Chat Send review panel")
  bottom_index = (top_index...lines.length).find { |index| lines[index].include?("└") } ||
    raise("current screen omitted the Chat Send review panel bottom edge")
  top = lines[top_index]
  left = top.index("┌") || raise("review panel omitted its left border")
  right = top.rindex("┐") || raise("review panel omitted its right border")
  assert(right > left, "review panel has invalid horizontal bounds")
  lines[top_index..bottom_index].map do |line|
    line[left + 1...right].to_s
  end.join("\n")
end

def provider_failure!(failures)
  return if failures.empty?
  raise "loopback provider fixture failed: #{failures.pop(true)}"
end

def await(label, seconds: 10.0, failures: nil)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  until yield
    provider_failure!(failures) if failures
    raise "timeout waiting for #{label}\n#{diagnostic_screen($pty_state)}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.02
  end
end

def stable_screen_text(state, quiet_seconds: 0.18, wait_seconds: 2.5)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait_seconds
  prior = nil
  stable_since = nil
  loop do
    snapshot = state[:mutex].synchronize do
      raise "PTY output drain failed: #{state[:screen_error]}" if state[:screen_error]
      [state[:screen].revision, state[:screen].rows.join("\n")]
    end
    if snapshot == prior
      stable_since ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return snapshot.last if Process.clock_gettime(Process::CLOCK_MONOTONIC) - stable_since >= quiet_seconds
    else
      prior = snapshot
      stable_since = nil
    end
    raise "timeout waiting for stable PTY screen" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.02
  end
end

def selected_palette_candidate(snapshot)
  snapshot.lines.each do |line|
    match = line.match(/>\s*(.+?)\s+\(([^)]+)\)/)
    return {line: line, title: match[1].strip, action: match[2].strip} if match
  end
  nil
end

def expected_palette_title(query)
  case query.downcase
  when "open file path" then "Open file"
  else query
  end
end

# This uses the same exact-title cycling strategy as the contextual-actions
# smoke so an F1 query cannot accidentally activate a neighboring result.
def select_exact_palette_candidate(writer, state, query)
  expected = expected_palette_title(query)
  visited = []
  40.times do
    snapshot = stable_screen_text(state)
    selected = selected_palette_candidate(snapshot)
    if selected.nil?
      raise "F1 query #{query.inspect} has no selected action row; screen:\n#{diagnostic_screen(state)}"
    end
    return selected if selected[:title].downcase == expected.downcase

    selected_key = "#{selected[:title]} (#{selected[:action]})"
    raise "F1 query #{query.inspect} has no exact #{expected.inspect} action; cycled through #{visited.inspect}" if visited.include?(selected_key)
    visited << selected_key
    key(writer, DOWN)
    await("F1 candidate movement for #{query.inspect}") do
      candidate = selected_palette_candidate(stable_screen_text(state))
      candidate && "#{candidate[:title]} (#{candidate[:action]})" != selected_key
    end
  end
  raise "F1 query #{query.inspect} did not reach exact #{expected.inspect} action"
end

def palette_action(writer, state, query, failures)
  key(writer, F1)
  type_text(writer, query)
  await("F1 action query #{query.inspect}", failures: failures) do
    screen_text(state).downcase.include?(query.downcase)
  end
  select_exact_palette_candidate(writer, state, query)
  key(writer, ENTER)
end

def selected_context_label(snapshot)
  snapshot.lines.each do |line|
    # The renderer numbers only the first nine menu rows; later selected rows
    # are still marked with `>` but omit the numeric prefix.
    match = line.match(/│\s*>\s*(?:\d+\)\s*)?(?:!\s*)?(.+?)\s*│\s*\z/)
    return match[1].strip if match
  end
  nil
end

def choose_chat_context(writer, state, label, failures)
  palette_action(writer, state, "Chat context", failures)
  await("Chat context picker with #{label.inspect}", failures: failures) do
    text = screen_text(state)
    text.include?("Chat context") && text.include?("Project navigation") &&
      text.include?("Project navigation + read")
  end

  16.times do
    current = selected_context_label(stable_screen_text(state))
    break if current == label
    previous = current
    key(writer, DOWN)
    await("Chat context selection movement") do
      selected_context_label(stable_screen_text(state)) != previous
    end
  end
  selected = selected_context_label(stable_screen_text(state))
  assert(selected == label,
         "Chat context picker did not reach exact #{label.inspect}; selected #{selected.inspect}\n#{stable_screen_text(state)}")
  key(writer, ENTER)
  await("selected Chat context #{label.inspect}", failures: failures) do
    screen_text(state).include?(label)
  end
end

def focus_command(writer, state, label, failures)
  palette_action(writer, state, label, failures)
  await("F1 action #{label.inspect} close", failures: failures) do
    text = screen_text(state)
    !text.include?(" Actions ") && !text.include?(" Command ")
  end
end

def open_send_review(writer, state, prompt, failures)
  focus_command(writer, state, "Focus Chat", failures)
  type_text(writer, prompt)
  key(writer, ENTER)
  await("Chat Send review", failures: failures) do
    screen_text(state).downcase.include?("review chat send")
  end
  stable_screen_text(state)
end

def approve_send(writer, state, failures)
  key(writer, "y")
  await("provider completion sentinel", seconds: 15.0, failures: failures) do
    screen_text(state).include?("CHAT_NAVIGATION_COMPLETE_SENTINEL")
  end
end

def assert_no_request_yet(count, expected, label)
  sleep 0.18
  actual = count[:mutex].synchronize { count[:value] }
  assert(actual == expected, "#{label} contacted the provider before explicit Y approval: count=#{actual}, expected=#{expected}")
end

def read_exact(socket, count)
  output = +""
  while output.bytesize < count
    part = socket.read(count - output.bytesize)
    raise "truncated loopback request body" unless part
    output << part
  end
  output
end

def read_chunked(socket)
  output = +""
  loop do
    size_line = socket.gets("\r\n") || raise("truncated chunked request")
    size = size_line.split(";", 2).first.to_i(16)
    break if size.zero?
    output << read_exact(socket, size)
    raise "invalid chunk terminator" unless socket.read(2) == "\r\n"
  end
  output
end

def receive_http(socket)
  request_line = socket.gets("\r\n") || raise("empty loopback request")
  headers = {}
  while (line = socket.gets("\r\n")) && line != "\r\n"
    name, value = line.split(":", 2)
    headers[name.downcase] = value.to_s.strip
  end
  body = if headers["transfer-encoding"]&.downcase == "chunked"
           read_chunked(socket)
         else
           read_exact(socket, headers.fetch("content-length", "0").to_i)
         end
  method, path, = request_line.split(" ", 3)
  {method: method, path: path, headers: headers, body: body}
end

def sse_chunk(delta, finish_reason)
  value = {
    "id" => "chatcmpl-navigation-fixture",
    "object" => "chat.completion.chunk",
    "created" => 0,
    "model" => "fixture-model",
    "choices" => [{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}],
  }
  "data: #{JSON.generate(value)}\n\n"
end

def sse_tool_calls(calls, prefix)
  chunks = calls.each_with_index.map do |call, index|
    {
      "index" => index,
      "id" => "#{prefix}-#{index}",
      "type" => "function",
      "function" => {"name" => call.fetch(:name), "arguments" => JSON.generate(call.fetch(:arguments))},
    }
  end
  sse_chunk({"tool_calls" => chunks}, nil) + sse_chunk({}, "tool_calls") + "data: [DONE]\n\n"
end

def sse_complete
  sse_chunk({"content" => "CHAT_NAVIGATION_COMPLETE_SENTINEL"}, nil) +
    sse_chunk({}, "stop") + "data: [DONE]\n\n"
end

def write_sse(socket, payload)
  socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" \
               "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
end

def current_turn_messages(body)
  messages = body.fetch("messages")
  user_index = messages.rindex { |message| message["role"] == "user" } ||
    raise("provider request omitted its current user prompt")
  messages.drop(user_index)
end

def current_user_content(body)
  user = current_turn_messages(body).find { |message| message["role"] == "user" } ||
    raise("provider request omitted current user message")
  user.fetch("content")
end

def tool_names(body)
  body.fetch("tools", []).map { |tool| tool.dig("function", "name") }
end

def reviewed_read_identity(body)
  definition = body.fetch("tools").find do |tool|
    tool.dig("function", "name") == "editor_read_buffer"
  end || raise("read-enabled navigation schema omitted editor_read_buffer")
  properties = definition.dig("function", "parameters", "properties") ||
    raise("read-buffer schema omitted parameter properties")
  id_description = properties.dig("buffer_id", "description").to_s
  revision_description = properties.dig("revision", "description").to_s
  id = id_description.match(/Approved buffer ID: (.+)\z/)&.[](1) ||
    raise("read schema omitted its exact reviewed buffer ID")
  revision = revision_description.match(/Approved revision: (.+)\z/)&.[](1) ||
    raise("read schema omitted its exact reviewed revision")
  [id, revision]
end

def tool_result(body, call_id)
  message = body.fetch("messages").reverse.find do |entry|
    entry["role"] == "tool" && entry["tool_call_id"] == call_id
  end || raise("provider continuation omitted tool result #{call_id.inspect}")
  JSON.parse(message.fetch("content"))
end

def assert_ok_result(body, call_id, label)
  result = tool_result(body, call_id)
  assert(result["status"] == "ok", "#{label} failed: #{result.inspect}")
  result.fetch("data")
end

def result_buffer(data, path)
  buffer = data.fetch("buffers").find { |entry| entry["path"] == path } ||
    raise("live-buffer result omitted #{path.inspect}: #{data.inspect}")
  assert(!buffer.fetch("buffer_id").to_s.empty?, "live-buffer result omitted opaque buffer ID")
  assert(!buffer.fetch("revision").to_s.empty?, "live-buffer result omitted revision")
  buffer
end

def assert_navigation_tools(body, read: false)
  expected = ["editor_list_buffers", "editor_find_files", "editor_open_file", "editor_focus_buffer"]
  expected << "editor_read_buffer" if read
  actual = tool_names(body)
  assert(actual == expected, "unexpected navigation tool surface: #{actual.inspect}; expected #{expected.inspect}")
  forbidden = ["editor_propose_edits", "run_approved_lua_script", "debug_snapshot", "debug.snapshot"]
  present = actual & forbidden
  assert(present.empty?, "navigation context exposed forbidden tools: #{present.inspect}")
end

def validate_initial_navigation_request(request, body, project, prompt, read: false,
                                        approved_id: nil, approved_revision: nil)
  assert(request[:method] == "POST", "fixture did not receive POST")
  assert(request[:path] == "/v1/chat/completions", "fixture received unexpected endpoint path")
  assert(request[:headers]["authorization"] == "Bearer #{FIXTURE_KEY}",
         "loopback fixture did not receive only its synthetic authorization key")
  assert(!request[:body].include?(FIXTURE_KEY), "synthetic credential leaked into request body")
  assert_navigation_tools(body, read: read)
  raw = request[:body]
  [project, DISK_CHOSEN, UNSAVED_CHOSEN, OTHER_FILE].each do |secret_or_path|
    assert(!raw.include?(secret_or_path), "unread source or absolute project path leaked before an approved read")
  end
  user = current_user_content(body)
  assert(user.include?(prompt), "provider request omitted the reviewed user prompt")
  if read
    assert(user.include?("User-reviewed exact project file read scope"), "read turn omitted exact-scope disclosure")
    assert(user.include?(approved_id) && user.include?(approved_revision), "user message omitted reviewed buffer identity/revision")
    assert(user.include?("chosen.cr"), "user message omitted the reviewed project-relative path")
  else
    assert(user.include?("Project navigation only"), "navigation-only turn omitted its metadata-only scope")
    assert(!user.include?("Source location metadata"), "navigation-only user message disclosed a selected source path")
  end
end

def start_fake_provider(project, reviewed_identity)
  listener = TCPServer.new("127.0.0.1", 0)
  failures = Queue.new
  count = {mutex: Mutex.new, value: 0}
  turn_counts = {mutex: Mutex.new, values: {NAV_PROMPT => 0, READ_PROMPT => 0}}

  thread = Thread.new do
    loop do
      socket = listener.accept
      begin
        request = nil
        Timeout.timeout(10.0) { request = receive_http(socket) }
        body = JSON.parse(request.fetch(:body))
        user = current_user_content(body)
        prompt = if user.include?(NAV_PROMPT)
                   NAV_PROMPT
                 elsif user.include?(READ_PROMPT)
                   READ_PROMPT
                 else
                   raise "provider received an unknown navigation smoke prompt"
                 end
        if prompt == NAV_PROMPT
          # Recheck each wire turn, including continuation histories: the
          # navigation-only transcript must never grow source text or an
          # absolute project path after tools run.
          validate_initial_navigation_request(request, body, project, NAV_PROMPT)
        end
        request_number = turn_counts[:mutex].synchronize do
          turn_counts[:values][prompt] += 1
        end
        count[:mutex].synchronize { count[:value] += 1 }

        if request_number == 1
          if prompt == NAV_PROMPT
            calls = [
              {name: "editor_list_buffers", arguments: {"offset" => 0, "limit" => 8}},
              {name: "editor_find_files", arguments: {"query" => "chosen.cr", "limit" => 8}},
              {name: "editor_open_file", arguments: {"path" => "chosen.cr"}},
            ]
            response = sse_tool_calls(calls, "navigation-initial")
          else
            approved_id, approved_revision = reviewed_read_identity(body)
            expected_identity = reviewed_identity[:mutex].synchronize { reviewed_identity[:value] }
            assert(expected_identity == [approved_id, approved_revision],
                   "read schema identity/revision did not match the exact buffer reviewed in the UI")
            validate_initial_navigation_request(request, body, project, READ_PROMPT,
              read: true, approved_id: approved_id, approved_revision: approved_revision)
            response = sse_tool_calls([
              {name: "editor_open_file", arguments: {"path" => "other.cr"}},
            ], "read-open-other")
          end
        elsif prompt == NAV_PROMPT
          case request_number
          when 2
            initial_buffers = assert_ok_result(body, "navigation-initial-0", "initial live-buffer list")
            assert(initial_buffers.fetch("buffers").empty?,
                   "navigation smoke did not start with no file-backed editor buffer open")
            files = assert_ok_result(body, "navigation-initial-1", "project path search")
            found = files.fetch("paths").map { |entry| entry.fetch("path") }
            assert(found.include?("chosen.cr"), "project path search omitted chosen.cr: #{found.inspect}")
            opened = assert_ok_result(body, "navigation-initial-2", "project file open")
            assert(opened["opened"] == true && opened["path"] == "chosen.cr",
                   "open-file result changed or omitted the selected project path")
            response = sse_tool_calls([
              {name: "editor_list_buffers", arguments: {"offset" => 0, "limit" => 8}},
            ], "navigation-after-open")
          when 3
            data = assert_ok_result(body, "navigation-after-open-0", "post-open live-buffer list")
            buffer = result_buffer(data, "chosen.cr")
            response = sse_tool_calls([
              {name: "editor_focus_buffer", arguments: {
                "buffer_id" => buffer.fetch("buffer_id"),
                "revision" => buffer.fetch("revision"),
              }},
            ], "navigation-focus")
          when 4
            focused = assert_ok_result(body, "navigation-focus-0", "focus exact live buffer")
            assert(focused["focused"] == true, "focus-buffer tool did not report success")
            response = sse_complete
          else
            raise "navigation-only turn exceeded four provider requests"
          end
        else
          approved_id, approved_revision = reviewed_read_identity(body)
          expected_identity = reviewed_identity[:mutex].synchronize { reviewed_identity[:value] }
          assert(expected_identity == [approved_id, approved_revision],
                 "read schema identity/revision changed from the exact buffer reviewed in the UI")
          case request_number
          when 2
            opened = assert_ok_result(body, "read-open-other-0", "open unapproved second file")
            assert(opened["opened"] == true && opened["path"] == "other.cr",
                   "agent did not open the expected second project file")
            response = sse_tool_calls([
              {name: "editor_list_buffers", arguments: {"offset" => 0, "limit" => 8}},
            ], "read-list-after-open")
          when 3
            data = assert_ok_result(body, "read-list-after-open-0", "list buffers after navigation")
            other = result_buffer(data, "other.cr")
            original = result_buffer(data, "chosen.cr")
            assert(original.fetch("buffer_id") == approved_id,
                   "opening another file changed the approved buffer identity")
            response = sse_tool_calls([
              {name: "editor_focus_buffer", arguments: {
                "buffer_id" => other.fetch("buffer_id"),
                "revision" => other.fetch("revision"),
              }},
              {name: "editor_read_buffer", arguments: {
                "buffer_id" => approved_id,
                "revision" => approved_revision,
                "start_line" => 1,
                "line_count" => 8,
                "start_column" => 0,
                "max_columns" => 512,
              }},
              {name: "editor_read_buffer", arguments: {
                "buffer_id" => other.fetch("buffer_id"),
                "revision" => other.fetch("revision"),
                "start_line" => 1,
                "line_count" => 8,
                "start_column" => 0,
                "max_columns" => 512,
              }},
            ], "read-after-focus")
          when 4
            focused = assert_ok_result(body, "read-after-focus-0", "focus unapproved file")
            assert(focused["focused"] == true, "focus of the new file did not complete")
            approved = assert_ok_result(body, "read-after-focus-1", "read exact reviewed buffer after focus moved")
            assert(approved["buffer_id"] == approved_id && approved["revision"] == approved_revision,
                   "approved read result changed its reviewed ID or revision")
            assert(approved["path"] == "chosen.cr", "approved read result changed its reviewed path")
            returned_text = approved.fetch("lines").map { |line| line.fetch("text") }.join("\n")
            assert(returned_text.include?(UNSAVED_CHOSEN), "approved read omitted the unsaved buffer text")
            denied = tool_result(body, "read-after-focus-2")
            assert(denied["status"] == "denied",
                   "read of the newly focused, unapproved buffer was not denied: #{denied.inspect}")
            response = sse_complete
          else
            raise "read-navigation turn exceeded four provider requests"
          end
        end

        write_sse(socket, response)
      rescue IOError, Errno::EPIPE, Errno::ECONNRESET
        # The editor may close a completed stream after [DONE].
      rescue StandardError => error
        failures << "#{error.class}: #{error.message}"
        begin
          socket.write("HTTP/1.1 500 Fixture Failure\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        rescue StandardError
        end
      ensure
        socket.close rescue nil
      end
    end
  rescue IOError, Errno::EBADF
    # Closing the listener is the fixture shutdown signal.
  end
  [listener, thread, failures, count, turn_counts, listener.addr[1]]
end

def child_alive?(pid)
  return false unless pid
  Process.waitpid(pid, Process::WNOHANG).nil?
rescue Errno::ECHILD
  false
end

def signal_child(pid, signal)
  Process.kill(signal, pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def stop_child(pid)
  return unless child_alive?(pid)
  signal_child(pid, "TERM")
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
  while child_alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    sleep 0.02
  end
  return unless child_alive?(pid)
  signal_child(pid, "KILL")
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
  while child_alive?(pid) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    sleep 0.02
  end
end

temp_root = Dir.mktmpdir("adamantine-chat-navigation-")
root = File.realpath(temp_root)
project = File.join(root, "project")
state_home = File.join(root, "state")
FileUtils.mkdir_p(project, mode: 0o700)
Dir.mkdir(state_home, 0o700)
chosen_path = File.join(project, "chosen.cr")
other_path = File.join(project, "other.cr")
chosen_disk_text = "#{DISK_CHOSEN}\n"
other_disk_text = "#{OTHER_FILE}\n"
File.binwrite(chosen_path, chosen_disk_text)
File.binwrite(other_path, other_disk_text)
chosen_digest = Digest::SHA256.file(chosen_path).hexdigest
other_digest = Digest::SHA256.file(other_path).hexdigest

listener = provider_thread = reader = slave = child_pid = drain = nil
failures = provider_count = turn_counts = nil
reviewed_identity = {mutex: Mutex.new, value: nil}
state = {mutex: Mutex.new, screen: PtyScreen.new(WIDTH, HEIGHT), screen_error: nil}
$pty_state = state

begin
  listener, provider_thread, failures, provider_count, turn_counts, provider_port =
    start_fake_provider(project, reviewed_identity)
  config = File.join(root, "config.json")
  File.write(config, JSON.generate({
    "chat" => {
      "enabled" => true,
      "endpoint" => "http://127.0.0.1:#{provider_port}/v1/chat/completions",
      "model" => "fixture-model",
      "key_env" => KEY_ENV,
      "max_completion_tokens" => 64,
    },
  }))

  child_env = {
    "TERM" => "xterm-256color",
    "PATH" => ENV.fetch("PATH", "/usr/bin:/bin"),
    "LANG" => ENV.fetch("LANG", "C.UTF-8"),
    "HOME" => state_home,
    "XDG_CONFIG_HOME" => File.join(state_home, "config"),
    "XDG_CACHE_HOME" => File.join(state_home, "cache"),
    "XDG_STATE_HOME" => state_home,
    "ADAMANTINE_STATE_HOME" => state_home,
    "ADAMANTINE_SESSION" => "0",
    "ADAMANTINE_RECOVERY" => "0",
    KEY_ENV => FIXTURE_KEY,
  }

  Timeout.timeout(timeout_seconds) do
    reader, slave = PTY.open
    reader.winsize = [HEIGHT, WIDTH]
    child_pid = Process.spawn(child_env, binary, project, "--config", config, "--no-lsp",
                              in: slave, out: slave, err: slave, unsetenv_others: true)
    drain = Thread.new do
      begin
        loop do
          chunk = reader.readpartial(65_536)
          state[:mutex].synchronize { state[:screen].feed(chunk) }
        end
      rescue EOFError, Errno::EIO
        nil
      rescue StandardError => error
        state[:mutex].synchronize { state[:screen_error] ||= "#{error.class}: #{error.message}" }
      end
    end
    slave.close
    slave = nil

    await("production App readiness") do
      state[:mutex].synchronize do
        state[:screen].revision.positive? && state[:screen].alternate_screen? &&
          state[:screen].kitty_keyboard_enabled? && state[:screen].include?("Adamantine")
      end
    end
    assert_no_request_yet(provider_count, 0, "startup")
    assert(!screen_text(state).include?(FIXTURE_KEY), "synthetic provider key appeared on screen")
    assert(!screen_text(state).include?(DISK_CHOSEN), "smoke unexpectedly started with an editor open")

    # The real F1 context picker must prepare root-only navigation while there
    # is no file-backed editor. Opening the review is still not Send approval.
    choose_chat_context(reader, state, "Project navigation", failures)
    review = open_send_review(reader, state, "#{NAV_PROMPT}: find the fixture by path and open it.", failures)
    review_panel = review_panel_text(review)
    # The fixed-width panel wraps long disclosures at arbitrary character
    # boundaries, sometimes splitting words. Compare only its extracted text
    # with whitespace removed; do not normalize source-sentinel checks below.
    review_text = review_panel.gsub(/\s+/, "").downcase
    ["project access", "navigation", "no proposals, lua scripts or debugger access",
     "editor source context: 0 bytes", "no new editor text is attached or readable",
     "reviewed conversation history is still sent", "project navigation + read"].each do |declaration|
      normalized_declaration = declaration.gsub(/\s+/, "").downcase
      assert(review_text.include?(normalized_declaration),
             "navigation-only Send review omitted #{declaration.inspect}; current review panel=#{review_panel[0, 2000].inspect}")
    end
    assert(!review_panel.include?(DISK_CHOSEN) && !review_panel.include?(OTHER_FILE),
           "navigation-only review previewed project source text")
    assert_no_request_yet(provider_count, 0, "navigation-only review")
    key(reader, "y")
    await("navigation-only provider completion", seconds: 20.0, failures: failures) do
      screen_text(state).include?("CHAT_NAVIGATION_COMPLETE_SENTINEL")
    end
    assert(screen_has?(state, DISK_CHOSEN), "project navigation did not open and focus chosen.cr for the user")
    assert(Digest::SHA256.file(chosen_path).hexdigest == chosen_digest,
           "opening/focusing chosen.cr changed its disk bytes")

    navigation_requests = turn_counts[:mutex].synchronize { turn_counts[:values][NAV_PROMPT] }
    assert(navigation_requests == 4, "navigation-only turn used #{navigation_requests} requests, expected 4")

    # Make an explicit in-memory-only edit; the next read receipt should bind
    # this exact existing buffer ID at its new revision, not its disk version.
    palette_action(reader, state, "New conversation", failures)
    await("new conversation reset", failures: failures) do
      screen_text(state).include?("New conversation")
    end
    focus_command(reader, state, "Focus editor", failures)
    await("opened project file focused for user", failures: failures) do
      screen_has?(state, DISK_CHOSEN)
    end
    type_text(reader, "#{UNSAVED_CHOSEN} ")
    await("unsaved buffer sentinel", failures: failures) { screen_has?(state, UNSAVED_CHOSEN) }
    assert(Digest::SHA256.file(chosen_path).hexdigest == chosen_digest,
           "typing unsaved content changed chosen.cr on disk")

    choose_chat_context(reader, state, "Project navigation + read", failures)
    read_review = open_send_review(reader, state, "#{READ_PROMPT}: locate the other file, but read only my reviewed buffer.", failures)
    read_panel = review_panel_text(read_review)
    normalized_review = read_panel.gsub(/\s+/, " ")
    ["project access", "navigation", "no proposals, lua scripts or debugger access",
     "initial editor context: 0 bytes", "exact buffer chosen.cr", "unsaved buffer"].each do |declaration|
      assert(normalized_review.downcase.include?(declaration),
             "read-enabled Send review omitted #{declaration.inspect}")
    end
    # Long opaque identifiers can wrap at a terminal side rail. Recover the
    # original token only from hexadecimal fragments surrounding the explicit
    # `, revision` delimiter in the visible reviewed disclosure.
    review_identity = normalized_review.match(/ID ([0-9a-f\s│]+),\s*revision ([0-9a-f\s│]+)/i) ||
      raise("read-enabled review omitted exact opaque buffer ID/revision: #{normalized_review}")
    approved_id = review_identity[1].gsub(/[^0-9a-f]/i, "")
    approved_revision = review_identity[2].gsub(/[^0-9a-f]/i, "")
    assert(!approved_id.empty? && !approved_revision.empty?, "reviewed buffer identity/revision was empty")
    reviewed_identity[:mutex].synchronize do
      reviewed_identity[:value] = [approved_id, approved_revision]
    end
    assert(!read_panel.include?(DISK_CHOSEN) && !read_panel.include?(UNSAVED_CHOSEN),
           "read-enabled review included an initial source preview")
    assert_no_request_yet(provider_count, 4, "read-enabled review")
    key(reader, "y")
    await("read-enabled provider completion", seconds: 20.0, failures: failures) do
      # The read tool result is returned to the provider before it completes;
      # this sentinel marks the final fourth provider response.
      screen_text(state).include?("CHAT_NAVIGATION_COMPLETE_SENTINEL")
    end

    read_requests = turn_counts[:mutex].synchronize { turn_counts[:values][READ_PROMPT] }
    assert(read_requests == 4, "read-enabled turn used #{read_requests} requests, expected 4")
    assert(provider_count[:mutex].synchronize { provider_count[:value] } == 8,
           "fixture observed an unexpected number of HTTP requests")
    assert(failures.empty?, "loopback provider failed: #{failures.pop(true) unless failures.empty?}")
    assert(screen_has?(state, OTHER_FILE), "navigation did not leave the newly opened other.cr visible")
    assert(!screen_text(state).include?(FIXTURE_KEY), "synthetic provider key appeared on screen")
    assert(Digest::SHA256.file(chosen_path).hexdigest == chosen_digest,
           "navigation or approved read changed chosen.cr on disk")
    assert(Digest::SHA256.file(other_path).hexdigest == other_digest,
           "navigation or denied read changed other.cr on disk")
    puts "PASS: F1 navigation is reviewed before loopback HTTP, opens/focuses from a no-file state without text export, and separately reviewed reads stay bound to the exact unsaved buffer while denying the newly focused file."
  end
ensure
  stop_child(child_pid)
  slave&.close rescue nil
  reader&.close rescue nil
  drain&.kill
  drain&.join(1)
  listener&.close rescue nil
  provider_thread&.kill
  provider_thread&.join(1)
  FileUtils.remove_entry(root) if root && File.directory?(root)
end
