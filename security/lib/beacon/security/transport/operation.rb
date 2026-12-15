# frozen_string_literal: true

module Beacon
  module Security
    module Transport
      # Absolute monotonic budget plus cooperative cancellation of the owned connection/RPC.
      class Operation
        class Expired < StandardError; end
        class Cancelled < StandardError; end
        attr_reader :deadline

        # @param deadline [Float] monotonic seconds
        def initialize(deadline)
          @deadline = deadline
          @mutex = Mutex.new
          @cancelled = false
        end

        # Monotonic time used by all delivery budgets.
        def self.now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end

        # Check both caller cancellation and the original absolute deadline.
        def remaining
          raise Cancelled if @cancelled

          value = @deadline - self.class.now
          raise Expired unless value.positive?

          value
        end

        # Register an owned I/O resource. A late resolver cannot register or send.
        def own(resource, &cancel)
          cleanup = cancel || -> { resource.close }
          @mutex.synchronize do
            begin
              remaining
            rescue Expired, Cancelled
              cleanup.call
              raise
            end
            @cancel = cleanup
          end
          resource
        end

        # Wake backoff or I/O within a small bounded polling interval.
        def cancel
          @mutex.synchronize do
            @cancelled = true
            @cancel&.call
          rescue IOError, SystemCallError
            nil
          end
        end

        # Interruptible wait without resetting the delivery budget.
        def wait(seconds)
          until seconds <= 0
            interval = [seconds, remaining, 0.02].min
            sleep(interval)
            seconds -= interval
          end
          remaining
        end

        # Poll readiness while honoring cancellation and elapsed time.
        def ready(io, direction)
          loop do
            timeout = [remaining, 0.02].min
            readers, writers = direction == :read ? [[io], nil] : [nil, [io]]
            return if IO.select(readers, writers, nil, timeout)
          end
        end
      end

      # A sanitized transport failure; remote messages and credentials are never retained.
      class Failure < StandardError
        attr_reader :retryable, :too_large, :retry_after

        # @param retryable [Boolean] whole-request retry eligibility
        # @param too_large [Boolean] explicit size rejection, distinct from quota
        # @param retry_after [Float] minimum wait in seconds
        def initialize(retryable: false, too_large: false, retry_after: 0)
          super('Security transport failed')
          @retryable = retryable
          @too_large = too_large
          @retry_after = retry_after
        end
      end
    end
  end
end
