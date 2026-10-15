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
  abort "usage: ruby scripts/smoke_chat_context_actions.rb EDITOR_BIN [TIMEOUT_SECONDS]"
end
binary = File.realpath(binary)
abort "editor binary is not executable" unless File.file?(binary) && File.executable?(binary)
timeout_seconds = Float(ARGV[1] || "45")
abort "timeout must be between 10 and 120 seconds" unless timeout_seconds.between?(10.0, 120.0)

WIDTH = 112
HEIGHT = 30
F1 = "\eOP".freeze
ENTER = "\e[13u".freeze
SHIFT_ENTER = "\e[13;2u".freeze
ESCAPE = "\e[27u".freeze
DOWN = "\e[B".freeze
RIGHT = "\e[C".freeze
HOME = "\e[H".freeze
SHIFT_RIGHT = "\e[1;2C".freeze
CTRL_Z = "\e[122;5u".freeze
FIXTURE_KEY = "synthetic-context-action-fixture-key-not-a-credential".freeze
KEY_ENV = "ADAMANTINE_CHAT_CONTEXT_ACTION_FIXTURE_KEY".freeze
SOURCE_TEXT = "aaaTARGETzzz\r\nOUTSIDE_SENTINEL=1\r\n".freeze
PROPOSED_TEXT = "aaaFIXEDzzz\r\nOUTSIDE_SENTINEL=1\r\n".freeze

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

def fixture_screen_diagnostic(state)
  # Failure output is intentionally limited to the synthetic fixture UI. Never
  # let diagnostic rendering echo even the synthetic bearer credential.
  screen_text(state).gsub(FIXTURE_KEY, "[redacted fixture key]")
end

def fixture_cursor_diagnostic(state)
  state[:mutex].synchronize do
    screen = state[:screen]
    x = screen.instance_variable_get(:@x)
    y = screen.instance_variable_get(:@y)
    row = screen.rows[y].to_s
    cell = row[x].to_s
    "cursor=(#{x},#{y}) cell=#{cell.inspect} row=#{row.inspect}"
  end
end

def screen_has?(state, value)
  rows(state).any? { |row| row.include?(value) }
end

def await(label, seconds: 8.0)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  until yield
    raise "timeout waiting for #{label}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.02
  end
end

def palette_action(writer, state, query)
  key(writer, F1)
  type_text(writer, query)
  await("F1 action query #{query.inspect}") { screen_text(state).downcase.include?(query.downcase) }
  stable_screen_text(state)
  select_exact_palette_candidate(writer, state, query)
  key(writer, ENTER)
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
  when "explain selection" then "Explain selection in Chat"
  when "propose fix" then "Propose fix for selection in Chat"
  else query
  end
end

def select_exact_palette_candidate(writer, state, query)
  expected_title = expected_palette_title(query)
  await("F1 selected candidate row for #{query.inspect}") do
    snapshot = stable_screen_text(state)
    !selected_palette_candidate(snapshot).nil? || snapshot.include?("No matching actions")
  end
  visited = []
  40.times do
    snapshot = stable_screen_text(state)
    selected = selected_palette_candidate(snapshot)
    unless selected
      raise "F1 query #{query.inspect} has no selected action row; screen:\n#{fixture_screen_diagnostic(state)}"
    end
    return selected if selected[:title].downcase == expected_title.downcase

    selected_key = "#{selected[:title]} (#{selected[:action]})"
    raise "F1 query #{query.inspect} has no exact #{expected_title.inspect} action; " \
          "cycled through #{visited.map(&:inspect).join(', ')} and selected #{selected_key.inspect}" if visited.include?(selected_key)

    visited << selected_key
    key(writer, DOWN)
    begin
      await("F1 candidate movement for #{query.inspect}") do
        snapshot = stable_screen_text(state)
        candidate = selected_palette_candidate(snapshot)
        !candidate.nil? && "#{candidate[:title]} (#{candidate[:action]})" != selected_key
      end
    rescue RuntimeError => error
      snapshot = stable_screen_text(state)
      candidate = selected_palette_candidate(snapshot)
      raise "#{error.message}; candidate before=#{selected_key.inspect}; " \
            "candidate after=#{candidate && "#{candidate[:title]} (#{candidate[:action]})".inspect}\n" \
            "screen:\n#{snapshot.gsub(FIXTURE_KEY, "[redacted fixture key]")}"
    end
  end

  selected = selected_palette_candidate(stable_screen_text(state))
  raise "F1 query #{query.inspect} did not reach exact #{expected_title.inspect} action after 40 candidates; " \
        "last selected row was #{selected && selected[:line].strip.inspect}"
end

def await_action_palette_closed(state, label)
  await("F1 action palette close after #{label}") do
    text = screen_text(state)
    !text.include?(" Actions ") && !text.include?(" Command ")
  end
  stable_screen_text(state)
end

def stable_screen_text(state, quiet_seconds: 0.18, wait_seconds: 2.0)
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
    "id" => "chatcmpl-context-action-fixture",
    "object" => "chat.completion.chunk",
    "created" => 0,
    "model" => "fixture-model",
    "choices" => [{"index" => 0, "delta" => delta, "finish_reason" => finish_reason}],
  }
  "data: #{JSON.generate(value)}\n\n"
end

def sse_complete
  sse_chunk({"content" => "CONTEXT_ACTION_COMPLETE_SENTINEL"}, nil) +
    sse_chunk({}, "stop") + "data: [DONE]\n\n"
end

def sse_proposal(call_id, buffer_id, revision)
  args = {
    "buffer_id" => buffer_id,
    "revision" => revision,
    "edits" => [{
      "start_line" => 1, "start_column" => 3,
      "end_line" => 1, "end_column" => 9,
      "new_text" => "FIXED",
    }],
  }
  sse_chunk({"tool_calls" => [{
    "index" => 0,
    "id" => call_id,
    "type" => "function",
    "function" => {"name" => "editor_propose_edits", "arguments" => JSON.generate(args)},
  }]}, nil) + sse_chunk({}, "tool_calls") + "data: [DONE]\n\n"
end

def write_sse(socket, payload)
  socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" \
               "Content-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
end

def current_turn_messages(body)
  messages = body.fetch("messages")
  user_index = messages.rindex { |message| message["role"] == "user" } ||
    raise("provider request omitted the current user prompt")
  messages.drop(user_index)
end

def selected_source_content(body)
  content = body.fetch("messages").reverse.find { |message| message["role"] == "user" }.fetch("content")
  assert(content.include?("TARGET"), "approved request omitted the selected source")
  assert(!content.include?("OUTSIDE_SENTINEL"), "request disclosed source outside the selection")
  assert(!content.include?("aaaTARGETzzz"), "request disclosed bytes surrounding the selection")
  assert(content.match?(/main\.cr/i), "request omitted the project-relative source path")
  content
end

def proposal_schema_scope(body)
  tool = body.fetch("tools").find { |entry| entry.dig("function", "name") == "editor_propose_edits" } ||
    raise("selection Propose fix request omitted editor_propose_edits")
  properties = tool.dig("function", "parameters", "properties") ||
    raise("proposal schema omitted its properties")
  id = properties.dig("buffer_id", "description").to_s.match(/Approved buffer ID: ([^,\s]+)/)&.[](1) ||
    raise("proposal schema omitted its approved buffer identity")
  revision = properties.dig("revision", "description").to_s.match(/Approved revision: ([^,\s]+)/)&.[](1) ||
    raise("proposal schema omitted its approved source revision")
  [id, revision]
end

def latest_tool_call(messages)
  messages.reverse_each do |message|
    next unless message["role"] == "assistant" && message.key?("tool_calls")
    call = message.fetch("tool_calls").last
    function = call.fetch("function")
    args = function.fetch("arguments")
    args = JSON.parse(args) if args.is_a?(String)
    return {name: function.fetch("name"), arguments: args, id: call.fetch("id")}
  end
  nil
end

def latest_tool_result(messages)
  messages.reverse.find { |message| message["role"] == "tool" }
end

def start_fake_provider
  listener = TCPServer.new("127.0.0.1", 0)
  requests = Queue.new
  failures = Queue.new
  count = {mutex: Mutex.new, value: 0}
  thread = Thread.new do
    turns = 0
    loop do
      socket = listener.accept
      begin
        request = receive_http(socket)
        assert(request[:method] == "POST", "fixture did not receive POST")
        assert(request[:path] == "/v1/chat/completions", "fixture received an unexpected endpoint path")
        assert(request[:headers]["authorization"] == "Bearer #{FIXTURE_KEY}",
               "fixture did not receive only its synthetic key")
        text = request[:body].dup.force_encoding(Encoding::UTF_8)
        assert(!text.include?(FIXTURE_KEY), "synthetic key leaked into the JSON request body")
        body = JSON.parse(text)
        requests << request
        count[:mutex].synchronize { count[:value] += 1 }
        turn = current_turn_messages(body)
        call = latest_tool_call(turn)
        if call
          assert(call[:name] == "editor_propose_edits", "provider requested an unexpected tool")
          args = call.fetch(:arguments)
          assert(args.fetch("start_line", 1) == 1, "proposal did not use one-based source lines")
          assert(args.fetch("buffer_id") == proposal_schema_scope(body)[0] &&
                 args.fetch("revision") == proposal_schema_scope(body)[1],
                 "proposal changed the approved buffer receipt")
          expected = [{"start_line" => 1, "start_column" => 3,
                       "end_line" => 1, "end_column" => 9, "new_text" => "FIXED"}]
          assert(args.fetch("edits") == expected, "provider proposal widened or changed the selected edit")
          result_message = latest_tool_result(turn) || raise("proposal continuation omitted host result")
          result = JSON.parse(result_message.fetch("content"))
          assert(result["status"] == "ok", "host rejected the bounded selected proposal")
          data = result["data"] || {}
          assert(data["applied"] == false, "host applied the proposal before manual review")
          assert(data["pending_review"] == true || data["status"] == "pending_review",
                 "host result did not preserve manual review")
          payload = sse_complete
        else
          turns += 1
          content = selected_source_content(body)
          tool_names = body.fetch("tools", []).map { |entry| entry.dig("function", "name") }
          if turns == 1
            assert(content.downcase.include?("explain"), "first approved turn was not Explain selection")
            assert(tool_names.empty?, "read-only Explain selection exposed Chat tools")
            payload = sse_complete
          else
            assert(content.downcase.include?("propose") || content.downcase.include?("fix"),
                   "selection fix turn omitted its concise editable prompt")
            assert(tool_names.include?("editor_propose_edits"),
                   "Propose fix omitted selected proposal authority")
            buffer_id, revision = proposal_schema_scope(body)
            payload = sse_proposal("context-action-#{turns}", buffer_id, revision)
          end
        end
        write_sse(socket, payload)
      rescue IOError, Errno::EPIPE, Errno::ECONNRESET
        # The App can close a completed stream after receiving [DONE].
      rescue StandardError => error
        failures << "#{error.class}: #{error.message}"
        begin
          socket.write("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        rescue IOError, Errno::EPIPE
        end
      ensure
        socket.close rescue nil
      end
    end
  rescue IOError, Errno::EBADF
    # listener shutdown is the fixture stop signal
  end
  [listener, thread, requests, failures, count, listener.addr[1]]
end

def pop_request(requests, failures, label, seconds: 10.0)
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
  loop do
    return requests.pop(true) unless requests.empty?
    raise "fake provider failed during #{label}: #{failures.pop(true)}" unless failures.empty?
    raise "timeout waiting for provider request: #{label}" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.02
  end
end

def focus_and_select_target(writer, state)
  palette_action(writer, state, "Focus editor")
  await("editor focus") { screen_text(state).include?("aaaTARGETzzz") }
  key(writer, HOME)
  3.times { key(writer, RIGHT) }
  6.times { key(writer, SHIFT_RIGHT) }
end

def open_send_review(writer, state)
  key(writer, ENTER)
  await("Chat Send review") do
    text = screen_text(state).downcase
    text.include?("review chat send") || (text.include?("send this prompt") && text.include?("selection"))
  end
  stable = stable_screen_text(state).downcase
  assert(stable.include?("review chat send") || stable.include?("send this prompt"),
         "Chat Send review did not remain visible for explicit approval")
  assert(stable.include?("selection"), "Send review omitted selected authority")
end

def approve_send(writer, state)
  key(writer, "y")
  await("provider response") { screen_text(state).include?("CONTEXT_ACTION_COMPLETE_SENTINEL") }
end

def select_palette_action(writer, state, query)
  key(writer, F1)
  type_text(writer, query)
  await("F1 action search #{query.inspect}") { screen_text(state).downcase.include?(query.downcase) }
  select_exact_palette_candidate(writer, state, query)
  key(writer, ENTER)
  await_action_palette_closed(state, query)
  expected_draft = case query.downcase
                   when "explain selection" then "Explain the selected code."
                   when "propose fix" then "Propose a fix for the selected code."
                   end
  await("Chat selection action preparation") do
    text = screen_text(state).downcase
    text.include?("selection") && text.include?("main.cr") &&
      (!expected_draft || text.include?(expected_draft.downcase))
  end
end

listener, provider_thread, provider_requests, provider_failures, provider_count, provider_port = start_fake_provider
temp_root = Dir.mktmpdir("adamantine-chat-context-actions-")
root = File.realpath(temp_root)
project = File.join(root, "project")
state_home = File.join(root, "state")
FileUtils.mkdir_p(project, mode: 0o700)
Dir.mkdir(state_home, 0o700)
source = File.join(project, "main.cr")
File.binwrite(source, SOURCE_TEXT)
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

reader = slave = child_pid = drain = nil
state = {mutex: Mutex.new, screen: PtyScreen.new(WIDTH, HEIGHT), screen_error: nil}
original_digest = Digest::SHA256.file(source).hexdigest

begin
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
    sleep 0.2
    assert(provider_requests.empty? && provider_count[:mutex].synchronize { provider_count[:value] }.zero?,
           "startup contacted the loopback provider")
    assert(!screen_text(state).include?(FIXTURE_KEY), "synthetic fixture key appeared on screen")

    palette_action(reader, state, "open file path")
    type_text(reader, source)
    key(reader, ENTER)
    await("selected source opened") { screen_has?(state, "aaaTARGETzzz") }
    assert(Digest::SHA256.file(source).hexdigest == original_digest, "opening source changed disk bytes")

    # Quick Actions and F1 both expose the new actions. The action itself is
    # exercised through F1 below; this also covers the real configured shortcut.
    palette_action(reader, state, "Focus editor")
    key(reader, SHIFT_ENTER)
    await("Quick Actions discovery") do
      text = screen_text(state).downcase
      text.include?("quick actions") && text.include?("explain") && text.include?("propose")
    end
    quick_actions = stable_screen_text(state).downcase
    assert(quick_actions.include?("find in file") && quick_actions.include?("find backward") &&
           quick_actions.include?("find in project") && quick_actions.include?("replace text"),
           "Quick Actions changed one of the first four stable entries")
    key(reader, ESCAPE)

    # Explain is a selected-only read action. Nothing reaches the provider
    # until the explicit Send review is approved with y.
    focus_and_select_target(reader, state)
    select_palette_action(reader, state, "Explain selection")
    assert(provider_requests.empty?, "preparing Explain selection contacted the provider")
    open_send_review(reader, state)
    assert(provider_requests.empty?, "opening Send review contacted the provider")
    stable_screen_text(state).tap do |review|
      assert(review.downcase.include?("main.cr"), "Explain review omitted its project-relative source")
      compact_review = review.gsub(/\s+/, "")
      assert(compact_review.include?("1:3–1:9") || compact_review.include?("1:3-1:9"),
             "Explain review omitted the exact 1-based-line/0-based half-open selection range")
      assert(!review.include?("OUTSIDE_SENTINEL"), "Explain review showed source outside the selection")
    end
    approve_send(reader, state)
    explain_request = pop_request(provider_requests, provider_failures, "approved Explain selection")
    assert(JSON.parse(explain_request[:body]).fetch("messages").last["role"] == "user",
           "Explain provider request lost its user turn")
    palette_action(reader, state, "New conversation")

    # A selection A -> B -> A after the shortcut must not revive the frozen
    # source receipt. This refusal is local and must not add a provider request.
    focus_and_select_target(reader, state)
    select_palette_action(reader, state, "Explain selection")
    palette_action(reader, state, "Focus editor")
    await_action_palette_closed(state, "Focus editor")
    editor_focus_screen = stable_screen_text(state)
    editor_focus_cursor = fixture_cursor_diagnostic(state)
    key(reader, HOME)
    home_screen = stable_screen_text(state)
    home_cursor = fixture_cursor_diagnostic(state)
    assert(home_screen.downcase.include?("stale"),
           "HOME after exact Focus editor action did not visibly stale the prepared selection\n" \
           "cursor=#{home_cursor}\n#{home_screen.gsub(FIXTURE_KEY, '[redacted fixture key]')}")
    key(reader, SHIFT_RIGHT)
    first_shift_screen = stable_screen_text(state)
    first_shift_cursor = fixture_cursor_diagnostic(state)
    key(reader, HOME)
    3.times { key(reader, RIGHT) }
    6.times { key(reader, SHIFT_RIGHT) }
    drift_screen = stable_screen_text(state)
    assert(drift_screen.downcase.include?("stale"),
           "real editor selection A-B-A did not visibly invalidate the prepared action\n" \
           "after Focus editor (#{editor_focus_cursor}):\n#{editor_focus_screen.gsub(FIXTURE_KEY, '[redacted fixture key]')}\n" \
           "after HOME (#{home_cursor}):\n#{home_screen.gsub(FIXTURE_KEY, '[redacted fixture key]')}\n" \
           "after first Shift+Right (#{first_shift_cursor}):\n#{first_shift_screen.gsub(FIXTURE_KEY, '[redacted fixture key]')}\n" \
           "after selection A-B-A:\n#{drift_screen.gsub(FIXTURE_KEY, '[redacted fixture key]')}")
    palette_action(reader, state, "Focus Chat")
    await_action_palette_closed(state, "Focus Chat")
    focus_screen = stable_screen_text(state)
    focus_cursor = fixture_cursor_diagnostic(state)
    key(reader, ENTER)
    after_send = stable_screen_text(state)
    assert(!after_send.downcase.include?("review chat send") &&
           !after_send.downcase.include?("send this prompt"),
           "stale selection opened a Chat Send review instead of refusing locally\n" \
           "after selection A-B-A:\n#{drift_screen}\nafter Focus Chat (#{focus_cursor}):\n#{focus_screen}\n" \
           "after Send attempt:\n#{fixture_screen_diagnostic(state)}")
    assert(after_send.include?("Explain the selected code."),
           "stale selection refusal did not preserve the prepared Explain draft\n#{after_send}")
    palette_action(reader, state, "Switch Chat / Log")
    await_action_palette_closed(state, "Switch Chat / Log to inspect refusal")
    stale_refusal = stable_screen_text(state)
    assert(stale_refusal.downcase.include?("chat context is stale; choose chat context again"),
           "Send review did not record the specific local stale-context refusal in Log view\n#{stale_refusal}")
    palette_action(reader, state, "Switch Chat / Log")
    await_action_palette_closed(state, "Switch Chat / Log to restore draft")
    chat_after_refusal = stable_screen_text(state)
    assert(chat_after_refusal.include?("Explain the selected code."),
           "stale selection refusal did not preserve the prepared Explain draft after Log inspection\n#{chat_after_refusal}")
    assert(provider_requests.empty?, "stale selection attempt contacted the provider")
    assert(provider_count[:mutex].synchronize { provider_count[:value] } == 1,
           "stale selection attempt added an HTTP request")
    palette_action(reader, state, "New conversation")

    # Use the real F1 action for two selected-fix runs: first reject, then
    # explicitly accept, verify one Undo restores the buffer, and verify both
    # accepted and rejected edits remain unsaved on disk.
    2.times do |attempt|
      focus_and_select_target(reader, state)
      select_palette_action(reader, state, "Propose fix")
      open_send_review(reader, state)
      approve_send(reader, state)
      initial = pop_request(provider_requests, provider_failures, "selected fix turn #{attempt + 1}")
      assert(selected_source_content(JSON.parse(initial[:body])).include?("TARGET"),
             "selected fix provider request omitted selected content")
      continuation = pop_request(provider_requests, provider_failures, "selected fix proposal #{attempt + 1}")
      continuation_body = JSON.parse(continuation[:body])
      call = latest_tool_call(current_turn_messages(continuation_body)) ||
        raise("provider continuation omitted selected proposal tool call")
      assert(call[:name] == "editor_propose_edits", "selected fix changed its tool")
      result = latest_tool_result(current_turn_messages(continuation_body)) ||
        raise("provider continuation omitted host proposal result")
      ack = JSON.parse(result.fetch("content"))
      assert(ack["status"] == "ok" && (ack.dig("data", "pending_review") == true ||
             ack.dig("data", "status") == "pending_review"),
             "host did not keep the selected edit pending manual review")
      await("selected edit preview #{attempt + 1}") do
        text = screen_text(state).downcase
        text.include?("chat proposed edits") && text.include?("fixed")
      end
      preview = stable_screen_text(state)
      assert(preview.downcase.include?("not saved"), "selected edit preview omitted not-saved status")
      assert(preview.include?("FIXED"), "selected edit preview omitted candidate text")
      assert(Digest::SHA256.file(source).hexdigest == original_digest,
             "pending selected proposal changed disk bytes")

      if attempt.zero?
        key(reader, ESCAPE)
        await("manual selected-edit rejection") do
          !screen_text(state).downcase.include?("chat proposed edits") && screen_text(state).include?("aaaTARGETzzz")
        end
        assert(Digest::SHA256.file(source).hexdigest == original_digest,
               "manual rejection changed disk bytes")
        palette_action(reader, state, "New conversation")
      else
        key(reader, ENTER)
        await("manual selected-edit acceptance") do
          screen_text(state).include?("aaaFIXEDzzz") && !screen_text(state).downcase.include?("chat proposed edits")
        end
        assert(Digest::SHA256.file(source).hexdigest == original_digest,
               "manual acceptance saved editor changes")
        key(reader, CTRL_Z)
        await("one-Undo selected edit restoration") { screen_text(state).include?("aaaTARGETzzz") }
        assert(Digest::SHA256.file(source).hexdigest == original_digest,
               "Undo changed disk bytes")
      end
    end

    assert(provider_requests.empty?, "provider received an unplanned extra request")
    assert(provider_failures.empty?, "loopback provider failed: #{provider_failures.pop(true) unless provider_failures.empty?}")
    assert(provider_count[:mutex].synchronize { provider_count[:value] } == 5,
           "expected one Explain request plus two proposal rounds per fix, observed #{provider_count[:value]}")
    assert(!screen_text(state).include?(FIXTURE_KEY), "synthetic provider key appeared on screen")
    assert(Digest::SHA256.file(source).hexdigest == original_digest, "final editor state was saved unexpectedly")
    puts "PASS: F1 and Quick Actions discover selection actions; Explain waits for reviewed approval; selection ABA is refused locally; selected fixes remain manual, reject/accept safely, Undo once, and never save automatically."
  end
ensure
  stop_child(child_pid)
  slave&.close rescue nil
  reader&.close rescue nil
  drain&.kill
  drain&.join(1)
  listener.close rescue nil
  provider_thread.kill
  provider_thread.join(1)
  FileUtils.remove_entry(root) if root && File.directory?(root)
end
