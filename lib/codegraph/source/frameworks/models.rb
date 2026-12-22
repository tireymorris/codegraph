# frozen_string_literal: true

require "active_support/core_ext/string/inflections"
require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Classes kept in a database: Django, SQLAlchemy, JPA, Entity Framework, Eloquent, Doctrine, TypeORM, Drizzle, Prisma,
      # GORM, Diesel, Ecto, Exposed and Fluent. Adds their tables, columns and associations.
      class Models < Framework
        RELATIONS = /\A(ForeignKey|OneToOneField|ManyToManyField|ParentalKey|relationship|OneToMany|ManyToOne|ManyToMany|OneToOne|HasMany|HasOne|BelongsTo|BelongsToMany|ForeignKeyColumn|hasMany|hasOne|belongsTo|belongsToMany|hasManyThrough|hasOneThrough|morphMany|morphOne|has_many|has_one|belongs_to|many_to_many)\z/
        COLUMN_MARKS = /\A(Column|PrimaryGeneratedColumn|PrimaryColumn|CreateDateColumn|UpdateDateColumn|DeleteDateColumn|JoinColumn|Id|CreateIdColumn|PrimaryKey)\z/
        PRISMA_CALLS = /\A(find\w*|create\w*|update\w*|delete\w*|upsert|count|aggregate|groupBy)\z/
        DRIZZLE = %w[pgTable mysqlTable sqliteTable].freeze

        def link
          @tables = {}
          case language.name
          when :python then types.each { django(it) || sqlalchemy(it) }
          when :java, :kotlin, :scala then types.each { annotated(it) || exposed(it) }
          when :csharp then entity_framework
          when :php then types.each { eloquent(it) || annotated(it) }
          when :typescript then typescript
          when :go then types.each { gorm(it) }
          when :rust then types.each { diesel(it) }
          when :elixir then ecto
          when :swift then types.each { fluent(it) }
          end
          associate
        end

        private
        def back(type, table)
          return if table.to_s.empty?

          @tables[type] = table
          @graph.add_node("db:#{table}", kind: :table, name: table, lang:, file: type.file, line: type.raw[:line]) unless @graph.node?("db:#{table}")
          @graph.add_edge(type.id, "db:#{table}", :backed_by, file: type.file, line: type.raw[:line])
          true
        end

        def column(type, field, name = field.name)
          table = @tables[type]
          id = "db:#{table}.#{name}"
          unless @graph.node?(id)
            @graph.add_node(id, kind: :column, name: "#{table}.#{name}", lang:, file: field.file, line: field.raw[:line])
            @graph.add_edge("db:#{table}", id, :contains, file: field.file, line: field.raw[:line])
          end
          @graph.add_edge(field.id, id, :maps_to_column, file: field.file, line: field.raw[:line]) if @graph.node?(field.id)
        end

        def fields(type) = type.members.values.select { it.kind == :field }

        def related(type, target, file, line)
          (@related ||= []) << [type, target, file, line] if target
        end

        def associate
          Array(@related).uniq.each { |type, target, file, line| @graph.add_edge(type.id, target.id, :association, file:, line:) if @graph.node?(type.id) && @graph.node?(target.id) }
        end

        # The model a relation names, by class or in a string such as "shop.Order".
        def model(expr, file, owner, type)
          return type if [["str", "self"], ["str", "this"]].include?(expr)
          return model(expr[4], file, owner, type) if expr&.first == "fn"

          found = named(expr, file, owner)
          return found if found&.type?

          name = text(expr, file, owner)&.split(/[.\\]/)&.last
          name && (@program.type_named(name, file, owner)&.entity || by_name[name]&.first)
        end

        def by_name = @by_name ||= types.group_by(&:name)

        def django(type)
          return unless @program.descends_from?(type, "models.Model", "django.db.models.Model") || @program.external_bases(type).any? { it.match?(/\Adjango\..*\.(Model|AbstractUser|AbstractBaseUser)\z/) }

          meta = type.members["Meta"]
          return true if meta && meta.members["abstract"]&.raw&.dig(:value) == ["bool", true]

          app = type.file.split("/").then { |parts| (index = parts.index { it.match?(/\Amodels(\.py)?\z/) }) ? parts[index - 1] : parts[-2] }
          back(type, text(meta&.members&.[]("db_table")&.raw&.dig(:value), type.file) || "#{app}_#{type.name.downcase}") or return
          @program.lineage(type).each { |each| fields(each).each { django_field(type, it) } }
          true
        end

        def django_field(type, field)
          value = field.raw[:value]
          return unless value&.first == "call"

          name = @program.name_of(value[1]).to_s.split(".").last.to_s
          return unless name.end_with?("Field", "ForeignKey", "ParentalKey")

          if name.match?(RELATIONS)
            related(type, model(value[2].first || value[3][:to], field.file, field.raw[:parent], type), field.file, field.raw[:line])
            return if name == "ManyToManyField"
          end
          column(type, field, text(value[3][:db_column], field.file) || (name.match?(RELATIONS) ? "#{field.name}_id" : field.name))
        end

        def sqlalchemy(type)
          table = text(type.members["__tablename__"]&.raw&.dig(:value), type.file)
          table ||= type.name.downcase if @program.descends_from?(type, "SQLModel", "sqlmodel.SQLModel") && fields(type).any? { it.raw[:value]&.dig(3)&.key?(:primary_key) }
          return unless table

          back(type, table)
          fields(type).each do |field|
            value = field.raw[:value]
            name = value&.first == "call" ? @program.name_of(value[1]).to_s.split(".").last.to_s : ""
            if name.downcase == "relationship"
              related(type, model(value[2].first, field.file, field.raw[:parent], type) || held(field), field.file, field.raw[:line])
            elsif !field.name.start_with?("__")
              column(type, field) if name.match?(/column|Field/i) || Array(field.raw[:type]).first.to_s.end_with?("Mapped")
            end
          end
        end

        # The project type a field holds, inside a list or an option too.
        def held(field)
          value = @program.typed(field.raw[:type], field.file, field.raw[:parent])
          (@program.element(value) || value)&.entity
        end

        def annotated(type)
          return unless (entity = mark(type, "Entity", "Document", "Table"))

          _, args, options = mark(type, "Table") || entity
          return if type.kind == :interface

          name = [args.first, *options.values_at(:name, :value, :tableName, :collection)].filter_map { it&.first == "map" ? option(it, "name") : it }.filter_map { text(it, type.file) }.first
          back(type, name || type.name.underscore)
          @program.lineage(type).each { |each| fields(each).each { annotated_field(type, it) } }
          true
        end

        def option(map, name) = map[1].find { |key, _| key&.last == name }&.last

        def annotated_field(type, field)
          found = marks(field)
          return if field.raw[:static] || found.any? { it[0] == "Transient" }

          relation = found.find { it[0].match?(RELATIONS) }
          return related(type, model(relation[1].first || relation[2][:targetEntity], field.file, field.raw[:parent], type) || held(field), field.file, field.raw[:line]) if relation
          return if found.none? { it[0].match?(COLUMN_MARKS) || it[0].end_with?("Column") } && !%i[java kotlin].include?(language.name)

          _, args, options = found.find { it[0].match?(COLUMN_MARKS) }
          named = options && [options[:name], option(args.first || ["map", []], "name")].compact.first if args.nil? || args.first.nil? || args.first.first == "map"
          column(type, field, text(named, field.file) || (language.name == :typescript ? field.name : field.name.underscore))
        end

        def exposed(type)
          return unless type.bases.grep(String).any? { it.match?(/(\A|\.)(Table|IntIdTable|LongIdTable|UUIDTable|IdTable)\z/) }

          back(type, type.name.underscore)
          fields(type).each { column(type, it, text(it.raw[:value]&.dig(2)&.first, it.file) || it.name.underscore) }
        end

        def entity_framework
          sets = types.flat_map { |context| fields(context).select { Array(it.raw[:type]).first.to_s.match?(/\A(DbSet|IDbSet)\z/) } }
          sets.each { |set| held(set)&.then { back(it, text(mark(it, "Table")&.dig(1, 0), it.file) || set.name) unless @tables.key?(it) } }
          types.each { |type| back(type, text(mark(type, "Table")[1].first, type.file)) if mark(type, "Table") && !@tables.key?(type) }
          @tables.dup.each_key do |type|
            @program.lineage(type).each do |each|
              fields(each).each do |field|
                next if field.raw[:static]

                target = held(field)
                target && @tables.key?(target) ? related(type, target, field.file, field.raw[:line]) : column(type, field, text(mark(field, "Column")&.dig(1, 0), field.file) || field.name)
              end
            end
          end
        end

        def eloquent(type)
          return unless @program.external_bases(type).any? { it.match?(/\A(Illuminate\\.*\\(Model|Pivot|User)|Eloquent|Model|Authenticatable|Pivot)\z/) }

          return true if type.raw[:abstract]

          back(type, text(@program.member(type, "table")&.raw&.dig(:value), type.file) || type.name.underscore.pluralize)
          type.methods.each_value { |method| eloquent_relation(type, method) }
          true
        end

        def eloquent_relation(type, method)
          Array(method.raw[:returns]).each do |expr|
            expr = expr[1][1] while expr&.first == "call" && expr[1]&.first == "dot" && expr[1][1] != ["self"]
            next unless expr&.first == "call" && expr[1]&.first == "dot" && expr[1][2].match?(RELATIONS)

            related(type, model(expr[2].first, method.file, method.raw[:parent], type), method.file, method.raw[:line])
          end
        end

        def typescript
          types.each { annotated(it) }
          entities.each do |entity|
            value = entity.raw[:value]
            next if entity.callable? || value&.first != "call" || TEST_FILE.match?(entity.file)

            name = @program.name_of(value[1]).to_s.split(".").last
            next unless DRIZZLE.include?(name) || (name == "table" && value[2].size > 1) || (name == "model" && value[2].size == 2 && uses?(/\Amongoose/)) || (name == "define" && uses?(/\Asequelize/))

            table = text(value[2].first, entity.file) or next
            back(entity, table)
            Array((value[2][1][1] if value[2][1]&.first == "map")).filter_map(&:first).each { |key| bare_column(table, key.last, entity) }
          end
          prisma
        end

        def bare_column(table, name, entity, file = entity.file, line = entity.raw[:line])
          id = "db:#{table}.#{name}"
          return if @graph.node?(id)

          @graph.add_node(id, kind: :column, name: "#{table}.#{name}", lang:, file:, line:)
          @graph.add_edge("db:#{table}", id, :contains, file:, line:)
        end

        # `schema.prisma` declares the tables and `prisma.order.findMany()` uses them.
        def prisma
          models = @project.files.select { it.end_with?(".prisma") }.map { |file| prisma_models(file) }.reduce({}, :merge)
          return if models.empty?

          @program.facts.each do |file, data|
            data[:calls].each do |call|
              site = Site.new(file, call[:owner], call[:line], call[:expr])
              next unless site.name&.match?(PRISMA_CALLS) && site.receiver&.first == "dot" && (table = models[site.receiver[2]])

              from = @program.entity_at(file, call[:owner])
              from = from.container while from && !@graph.node?(from.id)
              @graph.add_edge(from&.id || file_node(file), "db:#{table}", :references, file:, line: call[:line], via: site.name)
            end
          end
        end

        def prisma_models(file)
          source = @project.read(file)
          found = source.to_enum(:scan, /^model\s+(\w+)\s*\{(.*?)^\}/m).map { [it[0], it[1], Regexp.last_match.pre_match.count("\n") + 1] }
          names = found.to_h { |name, body, _| [name, body[/@@map\("([^"]+)"\)/, 1] || name] }
          found.each do |name, body, line|
            @graph.add_node("db:#{names[name]}", kind: :table, name: names[name], lang:, file:, line:)
            body.each_line.with_index do |text, index|
              field, type = text.match(/\A\s+(\w+)\s+(\w+)/)&.captures
              next unless field

              if names.key?(type) then @graph.add_edge("db:#{names[name]}", "db:#{names[type]}", :association, file:, line: line + index)
              else
                bare_column(names[name], text[/@map\("([^"]+)"\)/, 1] || field, nil, file, line + index)
              end
            end
          end
          names.to_h { |name, table| [name[0].downcase + name[1..], table] }
        end

        def gorm(type)
          named = @program.method_named(type, "TableName")
          table = named && Array(named.raw[:returns]).filter_map { text(it, named.file) }.first
          table ||= type.name.underscore if fields(type).any? { it.raw[:tag].to_s.include?("xorm:") }
          table ||= type.name.underscore.pluralize if type.bases.grep(String).any? { it.end_with?("gorm.Model") } || fields(type).any? { it.raw[:tag].to_s.match?(/gorm:|xorm:/) }
          return unless table

          back(type, table)
          fields(type).each do |field|
            target = held(field)
            next related(type, target, field.file, field.raw[:line]) if target && target.kind == :class && target.name.match?(/\A[A-Z]/) && !target.equal?(type) && fields(target).size > 1

            column(type, field, field.raw[:tag].to_s[/(?:column:|db:")(\w+)/, 1] || field.name.underscore)
          end
        end

        def diesel(type)
          given = marks(type).find { |name, args, options| %w[diesel table_name sea_orm].include?(name) && (options[:table_name] || args.include?(["id", "table_name"])) } or return
          _, args, options = given
          table = text(options[:table_name], type.file) || args[args.index(["id", "table_name"]).to_i + 1]&.last
          back(type, table.to_s.split("::").last)
          fields(type).each { column(type, it) }
        end

        def ecto
          sites.each do |site|
            next if site.receiver

            type = @program.entity_at(site.file, site.owner) or next
            back(type, text(site.args.first, site.file)) if site.name == "schema" && site.args.first&.first == "str"
            next unless @tables.key?(type)

            bare_column(@tables[type], site.args.first[1], type, site.file, site.line) if site.name == "field" && site.args.first&.first == "str"
            related(type, model(site.args[1], site.file, site.owner, type), site.file, site.line) if site.name.to_s.match?(RELATIONS)
          end
        end

        def fluent(type)
          table = text(type.members["schema"]&.raw&.dig(:value), type.file) or return
          back(type, table)
          fields(type).each do |field|
            marked = marks(field).first or next
            %w[Parent OptionalParent Children Siblings OptionalChild].include?(marked[0]) ? related(type, held(field), field.file, field.raw[:line]) : column(type, field, text(marked[2][:key], field.file) || field.name)
          end
        end
      end
    end
  end
end
