require "spec"
require "http/server"
require "json"
require "../src/adamantine/chat_frontend"
require "../src/adamantine/chat_provider_config"
require "../src/adamantine/chat_provider_transport"

private class ChatNavigationProviderStub
  getter requests = Channel(String).new(4)

  @server : HTTP::Server
  @address : Socket::IPAddress
  @response_stream : String

  def initialize(response_stream : String? = nil)
    @response_stream = response_stream || chat_navigation_text_stream
    requests = @requests
    stream = @response_stream
    @server = HTTP::Server.new do |context|
      body = context.request.body.try(&.gets_to_end) || ""
      requests.send(body)
      context.response.status_code = 200
      context.response.headers["Content-Type"] = "text/event-stream"
      context.response.print(stream)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    spawn(name: "chat-navigation-provider-stub") { @server.listen }
    deadline = Time.instant + 5.seconds
    until @server.listening?
      raise "navigation provider stub did not start" unless (deadline - Time.instant).positive?
      select
      when timeout(1.millisecond)
      end
    end
  end

  def endpoint : String
    "http://127.0.0.1:#{@address.port}/v1/chat/completions"
  end

  def close : Nil
    @server.close unless @server.closed?
  end

  private def chat_navigation_text_stream : String
    chunks = [
      {"choices" => [{"index" => 0, "delta" => {"role" => "assistant", "content" => "ok"}, "finish_reason" => nil}]},
      {"choices" => [{"index" => 0, "delta" => {} of String => String, "finish_reason" => "stop"}]},
    ]
    chunks.map { |chunk| "data: #{chunk.to_json}\n\n" }.join + "data: [DONE]\n\n"
  end
end

private def chat_navigation_tool_stream(name : String, arguments : String) : String
  call = {
    "index"    => 0,
    "id"       => "navigation-call",
    "type"     => "function",
    "function" => {"name" => name, "arguments" => arguments},
  }
  chunks = [
    {"choices" => [{"index" => 0, "delta" => {"tool_calls" => [call]}, "finish_reason" => nil}]},
    {"choices" => [{"index" => 0, "delta" => {} of String => String, "finish_reason" => "tool_calls"}]},
  ]
  chunks.map { |chunk| "data: #{chunk.to_json}\n\n" }.join + "data: [DONE]\n\n"
end

private def chat_navigation_events_to_terminal(events : Channel(Adamantine::Chat::Event)) : Nil
  loop do
    select
    when event = events.receive
      raise "navigation provider turn failed: #{event.text}" if event.kind.failure?
      return if event.kind.complete?
    when timeout(5.seconds)
      raise "navigation provider turn timed out"
    end
  end
end

private def receive_chat_navigation_request(stub : ChatNavigationProviderStub) : String
  select
  when body = stub.requests.receive
    body
  when timeout(5.seconds)
    raise "navigation provider request was not sent"
  end
end

private def chat_navigation_provider_body(
  stub : ChatNavigationProviderStub,
  context : Adamantine::Chat::SubmissionContext,
  turn_id : UInt64,
) : JSON::Any
  handle = nil.as(Adamantine::Chat::Handle?)
  config = Adamantine::Chat::ProviderConfig.new(
    enabled: true,
    endpoint: stub.endpoint,
    model: "navigation-protocol-spec",
    key_env: ""
  )
  transport = Adamantine::Chat::ProviderTransport.new(config)
  events = Channel(Adamantine::Chat::Event).new(8)
  handle = transport.start(
    Adamantine::Chat::Request.new(turn_id, "locate the file", context),
    ->(event : Adamantine::Chat::Event) { events.send(event); nil }
  )
  body = JSON.parse(receive_chat_navigation_request(stub))
  chat_navigation_events_to_terminal(events)
  body
ensure
  handle.try(&.cancel)
end

describe Adamantine::Chat::ContextMode do
  it "admits navigation and separately scoped content reads" do
    Adamantine::Chat::ContextMode.parse?("ProjectNavigation").should_not be_nil
    Adamantine::Chat::ContextMode.parse?("ProjectNavigationRead").should_not be_nil

    navigation = Adamantine::Chat::ContextMode::ProjectNavigation
    navigation.navigation_context?.should be_true
    navigation.project_navigation?.should be_true
    navigation.project_navigation_read?.should be_false
    navigation.buffer_read_context?.should be_false
    navigation.tool_context?.should be_true
    navigation.proposal_context?.should be_false

    read = Adamantine::Chat::ContextMode::ProjectNavigationRead
    read.navigation_context?.should be_true
    read.project_navigation?.should be_false
    read.project_navigation_read?.should be_true
    read.buffer_read_context?.should be_true
    read.tool_context?.should be_true
    read.proposal_context?.should be_false
  end

  it "does not widen legacy read or proposal contexts into navigation" do
    Adamantine::Chat::ContextMode::BufferTools.navigation_context?.should be_false
    Adamantine::Chat::ContextMode::BufferTools.buffer_read_context?.should be_true
    Adamantine::Chat::ContextMode::SelectionProposals.navigation_context?.should be_false
    Adamantine::Chat::ContextMode::SelectionProposals.buffer_read_context?.should be_true
    Adamantine::Chat::ContextMode::SelectionProposals.proposal_context?.should be_true
    Adamantine::Chat::ContextMode::Selection.navigation_context?.should be_false
    Adamantine::Chat::ContextMode::Selection.buffer_read_context?.should be_false
  end
end

describe Adamantine::Chat::SubmissionContext do
  it "keeps navigation metadata-only with no implicit buffer receipt" do
    context = Adamantine::Chat::SubmissionContext.new(
      Adamantine::Chat::ContextMode::ProjectNavigation,
      "Project navigation"
    )
    context.text.should be_empty
    context.buffer_id.should be_nil
    context.revision.should be_nil
    context.source_path.should be_nil
    context.source_range.should be_nil
    context.lua_script_grant.should be_nil
  end

  it "rejects editor content and Lua grants in navigation-only context" do
    invalid_contexts = [
      -> { Adamantine::Chat::SubmissionContext.new(Adamantine::Chat::ContextMode::ProjectNavigation, "Navigation", "file text") },
      -> { Adamantine::Chat::SubmissionContext.new(Adamantine::Chat::ContextMode::ProjectNavigation, "Navigation", buffer_id: "buf-1") },
      -> { Adamantine::Chat::SubmissionContext.new(Adamantine::Chat::ContextMode::ProjectNavigation, "Navigation", revision: "rev-1") },
      -> { Adamantine::Chat::SubmissionContext.new(Adamantine::Chat::ContextMode::ProjectNavigation, "Navigation", source_path: "src/main.cr") },
      -> { Adamantine::Chat::SubmissionContext.new(Adamantine::Chat::ContextMode::ProjectNavigation, "Navigation", source_range: Adamantine::Chat::SourceRange.new(1, 0, 1, 1)) },
    ]
    invalid_contexts.each do |build|
      expect_raises(ArgumentError) { build.call }
    end

    grant = Adamantine::Chat::LuaScriptGrant.new("script-1", "Read helper", "a" * 64, [] of Adamantine::EditorTools::Capability)
    expect_raises(ArgumentError) do
      Adamantine::Chat::SubmissionContext.new(
        Adamantine::Chat::ContextMode::ProjectNavigation,
        "Navigation",
        lua_script_grant: grant
      )
    end
    expect_raises(ArgumentError) do
      Adamantine::Chat::SubmissionContext.new(
        Adamantine::Chat::ContextMode::ProjectNavigationRead,
        "Reviewed file",
        "",
        "buf-1",
        "rev-1",
        lua_script_grant: grant,
        source_path: "src/main.cr"
      )
    end
  end

  it "requires an exact reviewed read receipt and still forbids Lua and proposals" do
    context = Adamantine::Chat::SubmissionContext.new(
      Adamantine::Chat::ContextMode::ProjectNavigationRead,
      "Reviewed file",
      "",
      "buf-7",
      "rev-19",
      source_path: "src/main.cr",
      source_range: Adamantine::Chat::SourceRange.new(2, 1, 2, 8)
    )
    context.buffer_id.should eq("buf-7")
    context.revision.should eq("rev-19")
    context.source_path.should eq("src/main.cr")

    expect_raises(ArgumentError, /buffer ID/) do
      Adamantine::Chat::SubmissionContext.new(
        Adamantine::Chat::ContextMode::ProjectNavigationRead,
        "Reviewed file",
        "",
        revision: "rev-19",
        source_path: "src/main.cr"
      )
    end
    expect_raises(ArgumentError, /revision/) do
      Adamantine::Chat::SubmissionContext.new(
        Adamantine::Chat::ContextMode::ProjectNavigationRead,
        "Reviewed file",
        "",
        buffer_id: "buf-7",
        source_path: "src/main.cr"
      )
    end
    expect_raises(ArgumentError, /path/) do
      Adamantine::Chat::SubmissionContext.new(
        Adamantine::Chat::ContextMode::ProjectNavigationRead,
        "Reviewed file",
        "",
        "buf-7",
        "rev-19"
      )
    end
  end

  it "does not change the supported Lua grant capabilities" do
    grant = Adamantine::Chat::LuaScriptGrant.new(
      "script-2",
      "Approved helper",
      "b" * 64,
      [Adamantine::EditorTools::Capability::ReadEditor, Adamantine::EditorTools::Capability::ProposeEdits]
    )
    grant.effective_capabilities.should eq([
      Adamantine::EditorTools::Capability::ReadEditor,
      Adamantine::EditorTools::Capability::ProposeEdits,
    ])
  end
end

describe Adamantine::Chat::ProviderTransport do
  it "offers strict navigation schemas without source reads or source-path disclosure" do
    stub = ChatNavigationProviderStub.new
    context = Adamantine::Chat::SubmissionContext.new(
      Adamantine::Chat::ContextMode::ProjectNavigation,
      "Project navigation"
    )

    body = chat_navigation_provider_body(stub, context, 71_u64)
    functions = body["tools"].as_a.map { |tool| tool["function"] }
    functions.map { |function| function["name"].as_s }.should eq([
      "editor_list_buffers",
      "editor_find_files",
      "editor_open_file",
      "editor_focus_buffer",
    ])
    functions.each do |function|
      function["strict"].as_bool.should be_true
      parameters = function["parameters"]
      parameters["additionalProperties"].as_bool.should be_false
      properties = parameters["properties"].as_h
      required = parameters["required"].as_a.map(&.as_s)
      properties.keys.sort.should eq(required.sort)
    end
    list_properties = functions[0]["parameters"]["properties"]
    list_properties["offset"]["minimum"].as_i.should eq(0)
    list_properties["offset"]["maximum"].as_i.should eq(Int32::MAX)
    list_properties["limit"]["minimum"].as_i.should eq(1)
    list_properties["limit"]["maximum"].as_i.should eq(64)

    content = body["messages"].as_a.last["content"].as_s
    content.should contain("grants no source-text access")
    content.should contain("ask the user to review that exact file")
    content.should_not contain("source_path")
    content.should_not contain("file text")
  ensure
    stub.try(&.close)
  end

  it "adds only the exact read tool in the separately reviewed read context" do
    stub = ChatNavigationProviderStub.new
    context = Adamantine::Chat::SubmissionContext.new(
      Adamantine::Chat::ContextMode::ProjectNavigationRead,
      "Reviewed file",
      "",
      "buf-7",
      "rev-19",
      source_path: "src/main.cr",
      source_range: Adamantine::Chat::SourceRange.new(3, 2, 5, 7)
    )

    body = chat_navigation_provider_body(stub, context, 72_u64)
    functions = body["tools"].as_a.map { |tool| tool["function"] }
    functions.map { |function| function["name"].as_s }.should eq([
      "editor_list_buffers",
      "editor_find_files",
      "editor_open_file",
      "editor_focus_buffer",
      "editor_read_buffer",
    ])
    names = functions.map { |function| function["name"].as_s }
    names.should_not contain("editor_propose_edits")
    names.should_not contain("run_approved_lua_script")

    content = body["messages"].as_a.last["content"].as_s
    content.should contain("buf-7")
    content.should contain("rev-19")
    content.should contain("src/main.cr")
    content.should contain("another buffer never changes the read scope")
    content.should contain("selection_range below is informational only")
    content.should contain("bounded reads may cover the entire exact frozen buffer")
    read_description = functions.last["description"].as_s
    read_description.should contain("buf-7")
    read_description.should contain("rev-19")
  ensure
    stub.try(&.close)
  end

  it "translates provider navigation calls into existing typed editor requests" do
    stub = nil.as(ChatNavigationProviderStub?)
    handle = nil.as(Adamantine::Chat::Handle?)
    stub = ChatNavigationProviderStub.new(chat_navigation_tool_stream(
      "editor_open_file", {"path" => "src/main.cr"}.to_json
    ))
    config = Adamantine::Chat::ProviderConfig.new(
      enabled: true,
      endpoint: stub.endpoint,
      model: "navigation-protocol-spec",
      key_env: ""
    )
    transport = Adamantine::Chat::ProviderTransport.new(config)
    events = Channel(Adamantine::Chat::Event).new(4)
    context = Adamantine::Chat::SubmissionContext.new(
      Adamantine::Chat::ContextMode::ProjectNavigation,
      "Project navigation"
    )
    handle = transport.start(
      Adamantine::Chat::Request.new(73_u64, "open the located file", context),
      ->(event : Adamantine::Chat::Event) { events.send(event); nil }
    )

    JSON.parse(receive_chat_navigation_request(stub))["tools"].as_a.size.should eq(4)
    event = select
    when received = events.receive
      received
    when timeout(5.seconds)
      raise "navigation tool request timed out"
    end
    event.kind.should eq(Adamantine::Chat::Event::Kind::ToolRequest)
    request = JSON.parse(event.request_json.not_nil!)
    request["name"].as_s.should eq("editor.open_file")
    request["arguments"]["path"].as_s.should eq("src/main.cr")
  ensure
    handle.try(&.cancel)
    stub.try(&.close)
  end
end
