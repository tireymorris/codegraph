# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Work sent to a handler nobody names: queued jobs, events and their listeners, commands on a bus, signals.
      class Messages < Framework
        SEND = %w[
          send Send sendAsync SendAsync publish Publish publishAsync PublishAsync publishEvent dispatch Dispatch dispatchSync dispatchNow
          execute event emit raise fire notify Notify enqueue push invoke
        ].freeze
        STATIC_SEND = %w[dispatch dispatchSync dispatchNow dispatchIf dispatchUnless dispatchAfterResponse].freeze
        QUEUE = %w[delay apply_async apply s si send send_with_options enqueue defer].freeze
        HANDLE = %w[handle Handle HandleAsync handleAsync __invoke on consume Consume onApplicationEvent execute process onEvent].freeze
        LISTENERS = %w[EventListener TransactionalEventListener EventHandler CommandHandler QueryHandler EventsHandler Subscribe AsMessageHandler ApplicationModuleListener ObservesAsync].freeze
        ORDINARY_EVENTS = %w[error data end close finish change click open message exit connect connection disconnect ready abort drain input submit focus blur keydown keyup keypress scroll resize load unload].freeze

        def link
          tasks if language.name == :python
          signals if language.name == :python
          messages if %i[java kotlin csharp php typescript scala].include?(language.name)
          named_events if language.name == :typescript
        end

        private
        def from(site)
          entity = @program.entity_at(site.file, site.owner)
          entity = entity.container while entity && !@graph.node?(entity.id)
          entity&.id || file_node(site.file)
        end

        def dispatch(site, target, **)
          @graph.add_edge(from(site), target.id, :dispatches, file: site.file, line: site.line, via: site.name, **) if @graph.node?(target.id)
        end

        # Celery, Dramatiq, RQ and Huey: `send_invoice.delay(order)`.
        def tasks
          sites.each do |site|
            next unless QUEUE.include?(site.name) && site.receiver

            task = named(site.receiver, site.file, site.owner, site.line)
            next unless task

            dispatch(site, task) if task.callable? && marks(task).any? { |name, _| name.match?(/task|job|actor|celery/i) }
            run = task.type? && @program.method_named(task, "run")
            dispatch(site, run) if run
          end
        end

        def signals
          receivers = Hash.new { |hash, key| hash[key] = [] }
          entities.select(&:callable?).each do |function|
            _, args, options = mark(function, "receiver")
            next unless args

            wanted = args.first&.first == "list" ? args.first[1] : [args.first]
            wanted.each { |signal| receive(receivers, signal, options[:sender], function, function.file, function.raw[:line]) }
          end
          sites.select { it.name == "connect" && it.receiver && it.args.any? }.each do |site|
            handler = named(site.args.first, site.file, site.owner)
            receive(receivers, site.receiver, site.options[:sender], handler, site.file, site.line) if handler&.callable?
          end
          sites.each do |site|
            next unless %w[send send_robust asend].include?(site.name) && site.receiver

            signal = named(site.receiver, site.file, site.owner, site.line)
            receivers[signal].each { dispatch(site, it) } if signal && receivers.key?(signal)
          end
        end

        def receive(receivers, signal, sender, function, file, line)
          found = named(signal, file)
          receivers[found] << function if found
          model = sender && named(sender, file)
          @graph.add_edge(model.id, function.id, :callback, file:, line:, via: @program.name_of(signal)) if model&.type? && @graph.node?(model.id)
        end

        def messages
          index = handlers
          sites.each do |site|
            if SEND.include?(site.name)
              site.args.first(2).each do |arg|
                message = message_of(arg, site) or next
                [*index[message], own_handler(message, site)].compact.uniq.each { dispatch(site, it) }
              end
            end
            next unless STATIC_SEND.include?(site.name) && site.receiver

            type = named(site.receiver, site.file, site.owner)
            [*index[type], own_handler(type, site)].compact.uniq.each { dispatch(site, it) } if type&.type? && @program.method_named(type, site.name).nil?
          end
        end

        def message_of(arg, site)
          return if arg.nil? || %w[str fn list map].include?(arg.first)

          type = arg.first == "type" ? named(arg, site.file, site.owner) : @program.evaluate(arg, site.file, site.owner, site.line)&.then { it.entity if it.kind == :instance }
          type if type&.type?
        end

        # Laravel jobs carry their own `handle`.
        def own_handler(type, site) = (@program.method_named(type, "handle") if language.name == :php && !site.name.match?(/\A(send|execute|invoke|raise)\z/))

        # Message type => the methods that take it.
        def handlers
          index = Hash.new { |hash, key| hash[key] = [] }
          types.each do |type|
            _, args, = mark(type, *LISTENERS)
            handle = HANDLE.lazy.filter_map { type.methods[it] }.first
            Array(args).each { |arg| found = named(arg, type.file) and handle and index[found] << handle }
            type.methods.each_value do |method|
              next if method.abstract? || !(listener?(method) || (HANDLE.include?(method.name) && (handler?(type) || args)))

              param = method.raw[:params]&.find { Array(it[:type]).first && !Array(it[:type]).first.match?(/\A(\w+Context|CancellationToken)\z/) } || method.raw[:params]&.first
              message = param && @program.typed(param[:type], method.file, method.raw[:parent])
              message = message&.entity || message&.args&.first&.entity
              index[message] << method if message && !index[message].include?(method)
            end
          end
          index.default_proc = nil
          index
        end

        def listener?(method) = !mark(method, *LISTENERS).nil?

        def handler?(type) = type.name.match?(/(Handler|Listener|Consumer|Subscriber|Job)\z/) || type.bases.any? { (it.is_a?(Entity) ? it.name : it).to_s.match?(/(Handler|Listener|Consumer|Subscriber|ShouldQueue)\z/) } || type.file.match?(%r{/Listeners/})

        # `emitter.emit('order.paid')` reaches `emitter.on('order.paid', …)` and `@OnEvent('order.paid')`.
        def named_events
          index = Hash.new { |hash, key| hash[key] = [] }
          sites.each do |site|
            next unless %w[on once addListener subscribe].include?(site.name) && site.receiver && site.args.size > 1

            name = event_name(site) or next
            kind, target = handler(site.args[1], site)
            index[name] << target if kind == :known
          end
          entities.select(&:callable?).each { |method| marks(method).each { |name, args, _| event = %w[OnEvent].include?(name) && event_key(args.first, method.file) and index[event] << method.id } }
          sites.each do |site|
            next unless %w[emit emitAsync publish].include?(site.name) && site.receiver && (name = event_name(site)) && index.key?(name)

            index[name].uniq.each { @graph.add_edge(from(site), it, :dispatches, file: site.file, line: site.line, via: name, confidence: :inferred) }
          end
        end

        def event_name(site) = event_key(site.args.first, site.file, site.owner)

        def event_key(expr, file, owner = nil)
          expr = option_name(expr) || expr if expr&.first == "map"
          name = text(expr, file, owner)
          name unless name.nil? || name.include?("*") || ORDINARY_EVENTS.include?(name)
        end

        def option_name(map) = map[1].find { |key, _| key&.last == "name" }&.last
      end
    end
  end
end
