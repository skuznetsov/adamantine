require "json"

require "./chat_submission"
require "./editor_tools"
require "./editor_tools_controller"

module Adamantine
  # A root-only, no-file draft fence used by metadata navigation. This is
  # intentionally distinct from ChatContextPreparation, which binds a file and
  # an active editor view for existing content contexts.
  class ChatNavigationPreparation
    getter context : Chat::SubmissionContext
    getter tool_context : EditorTools::Context
    getter root_identity : String
    getter stale : Bool

    def initialize(@context : Chat::SubmissionContext,
                   @tool_context : EditorTools::Context, root_identity : String,
                   @stale : Bool = false)
      @root_identity = root_identity.dup
    end

    def mark_stale : Nil
      @stale = true
    end
  end

  # Owner-only copy of the navigation authority explicitly reviewed for one
  # Send. A read-enabled approval names one exact, already-open buffer; it does
  # not follow whichever editor later becomes active.
  class ChatNavigationApproval
    getter context : Chat::SubmissionContext
    getter root_identity : String
    getter provider_revision : UInt64
    getter review_lifetime_revision : UInt64
    getter source_buffer : OpenBuffer?
    getter source_reference : EditorToolsController::BufferReference?
    getter source_version : Int32?
    getter source_relative_path : String?

    def initialize(@context : Chat::SubmissionContext, root_identity : String,
                   @provider_revision : UInt64, @review_lifetime_revision : UInt64,
                   @source_buffer : OpenBuffer?,
                   @source_reference : EditorToolsController::BufferReference?,
                   @source_version : Int32?, source_relative_path : String?)
      @root_identity = root_identity.dup
      @source_relative_path = source_relative_path.try(&.dup)
    end
  end

  # Per-turn fence separate from ChatEditProposalReceipt. Navigation may change
  # focus, so its read check deliberately validates the frozen owner buffer and
  # revision without requiring that buffer to remain active.
  class ChatNavigationTurnReceipt
    getter context : Chat::SubmissionContext
    getter tool_context : EditorTools::Context
    getter root_identity : String
    getter provider_revision : UInt64
    getter frontend_lifetime_revision : UInt64
    getter generation : UInt64
    getter approval : ChatNavigationApproval

    def initialize(@approval : ChatNavigationApproval,
                   @tool_context : EditorTools::Context,
                   @frontend_lifetime_revision : UInt64,
                   @generation : UInt64)
      @context = @approval.context
      @root_identity = @approval.root_identity.dup
      @provider_revision = @approval.provider_revision
    end
  end

  module ChatNavigationController
    @chat_approved_navigation : ChatNavigationApproval? = nil
    @chat_navigation_turn_receipt : ChatNavigationTurnReceipt? = nil
    @chat_navigation_generation = 0_u64

    private def chat_navigation_context_session(context : Chat::SubmissionContext) : EditorTools::Session
      approval = @chat_approved_navigation
      raise "project navigation was not approved for this Send" unless approval
      frozen = approval.not_nil!
      raise "project navigation context does not match the reviewed Send" unless frozen.context == context
      raise "project navigation context is unavailable" unless context.mode.navigation_context?

      frontend = @chat_frontend || raise "Chat is unavailable"
      unless frontend.constructing_context_session?(context) &&
             frontend.lifetime_revision == (frozen.review_lifetime_revision &+ 1_u64)
        raise "project navigation turn was not constructed by the reviewed Send"
      end
      raise "project navigation provider changed after review" unless @chat_provider_revision == frozen.provider_revision

      owner_context = editor_tools_current_context
      raise "project navigation root changed after review" unless chat_root_identity(owner_context) == frozen.root_identity
      raise "project navigation source changed after review" unless chat_navigation_approval_source_current?(frozen, owner_context)

      @chat_navigation_generation &+= 1_u64
      receipt = ChatNavigationTurnReceipt.new(frozen, owner_context,
        frontend.lifetime_revision, @chat_navigation_generation)
      @chat_navigation_turn_receipt = receipt

      backend = EditorToolsController::Backend.new(
        -> { chat_navigation_scoped_context(context, receipt) },
        ->(request : EditorTools::Request, permit : EditorTools::ExecutionPermit) {
          execute_chat_navigation_tool(context, receipt, request, permit)
        }
      )
      EditorTools::Host.new(backend,
        EditorTools::Limits.new(max_calls: Chat::MAX_TOOL_ATTEMPTS)).open_session(
        EditorTools::Consumer::Chat,
        [EditorTools::Capability::ReadEditor, EditorTools::Capability::Navigate]
      )
    end

    private def chat_navigation_scoped_context(context : Chat::SubmissionContext,
                                               receipt : ChatNavigationTurnReceipt) : EditorTools::Context
      if chat_navigation_receipt_current?(context, receipt)
        receipt.tool_context
      else
        EditorTools::Context.new(receipt.tool_context.project_root,
          "chat-navigation-revoked-#{receipt.generation}")
      end
    rescue
      EditorTools::Context.new(receipt.tool_context.project_root,
        "chat-navigation-revoked-#{receipt.generation}")
    end

    private def execute_chat_navigation_tool(context : Chat::SubmissionContext,
                                             receipt : ChatNavigationTurnReceipt,
                                             request : EditorTools::Request,
                                             permit : EditorTools::ExecutionPermit) : JSON::Any
      require_editor_tools_permit!(permit)
      unless chat_navigation_receipt_current?(context, receipt)
        raise EditorTools::Failure.new(EditorTools::Status::Stale,
          "approved project navigation receipt is stale")
      end

      case request
      when EditorTools::ListBuffersRequest, EditorTools::FindFilesRequest,
           EditorTools::OpenFileRequest, EditorTools::FocusBufferRequest
        # Shared handlers perform the canonical path, modal, root and commit-
        # time permit checks. This session-level allowlist keeps the generic
        # ReadEditor routing capability from widening navigation authority.
      when EditorTools::ReadBufferRequest
        unless context.mode.project_navigation_read?
          raise EditorTools::Failure.new(EditorTools::Status::Denied,
            "source-text reads are not available in project navigation-only mode")
        end
        unless request.buffer_id == context.buffer_id && request.revision == context.revision
          raise EditorTools::Failure.new(EditorTools::Status::Denied,
            "read is outside the separately reviewed exact buffer")
        end
        unless chat_navigation_approval_source_current?(receipt.approval, permit.context)
          raise EditorTools::Failure.new(EditorTools::Status::Stale,
            "the separately reviewed read buffer changed or closed")
        end
      else
        raise EditorTools::Failure.new(EditorTools::Status::Denied,
          "project navigation does not allow proposals, scripts, debugger access, or other tools")
      end

      result = execute_editor_tool(request, permit)
      require_editor_tools_permit!(permit)
      unless chat_navigation_receipt_current?(context, receipt)
        raise EditorTools::Failure.new(EditorTools::Status::Stale,
          "approved project navigation receipt changed during the tool call")
      end
      result
    end

    private def chat_navigation_receipt_current?(context : Chat::SubmissionContext,
                                                 receipt : ChatNavigationTurnReceipt) : Bool
      return false unless context == receipt.context
      return false unless @chat_navigation_turn_receipt.try(&.same?(receipt)) == true
      return false unless @chat_navigation_generation == receipt.generation
      return false unless @chat_provider_revision == receipt.provider_revision

      frontend = @chat_frontend
      return false unless frontend
      live = frontend.not_nil!.active? || frontend.not_nil!.constructing_context_session?(context)
      return false unless live
      return false unless frontend.not_nil!.lifetime_revision == receipt.frontend_lifetime_revision

      current = editor_tools_current_context
      return false unless current == receipt.tool_context
      return false unless chat_root_identity(current) == receipt.root_identity
      chat_navigation_approval_source_current?(receipt.approval, current)
    rescue
      false
    end

    private def chat_navigation_approval_source_current?(approval : ChatNavigationApproval,
                                                         context : EditorTools::Context) : Bool
      submission = approval.context
      if submission.mode.project_navigation?
        return approval.source_buffer.nil? && approval.source_reference.nil? &&
          approval.source_version.nil? && approval.source_relative_path.nil? &&
          submission.buffer_id.nil? && submission.revision.nil? && submission.source_path.nil?
      end
      return false unless submission.mode.project_navigation_read?

      buffer = approval.source_buffer
      reference = approval.source_reference
      version = approval.source_version
      relative_path = approval.source_relative_path
      return false unless buffer && reference && version && relative_path
      owner = buffer.not_nil!
      frozen_reference = reference.not_nil!
      return false unless frozen_reference.owns?(owner)
      return false unless submission.buffer_id == frozen_reference.id
      return false unless submission.revision == frozen_reference.revision
      return false unless submission.source_path == relative_path
      return false unless owner.version == version
      return false unless @document_session.open_buffers[frozen_reference.owner_path]?.try(&.same?(owner))
      return false unless owner.path.to_s == frozen_reference.owner_path

      canonical = canonical_editor_tool_file(frozen_reference.owner_path, context)
      return false unless canonical
      return false unless editor_tools_relative_path(canonical.not_nil!, context) == relative_path
      registered = @editor_tools_buffer_refs[submission.buffer_id.not_nil!]?
      return false unless registered && registered.not_nil!.same?(frozen_reference)
      frozen_reference.refresh_revision!
      frozen_reference.id == submission.buffer_id && frozen_reference.revision == submission.revision
    rescue
      false
    end

    private def retire_chat_navigation_turn : Nil
      @chat_navigation_turn_receipt = nil
      @chat_navigation_generation &+= 1_u64
    end
  end
end
