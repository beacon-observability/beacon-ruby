# frozen_string_literal: true

# Copyright The OpenTelemetry Authors
#
# SPDX-License-Identifier: Apache-2.0

require 'strscan'

module OpenTelemetry
  module Helpers
    module SqlProcessor
      # Locate an insertion point in bytes. Only append and possible boundary
      # comments need quote-aware scanning.
      class DBMBoundary
        MARKER = /(?:db\.namespace|db\.system\.alias|db\.system\.name|deployment\.environment\.name|server\.address|service\.name|service\.version|traceparent)='/
        ORACLE_END = { '[' => ']', '{' => '}', '(' => ')', '<' => '>' }.freeze

        def initialize(sql, system)
          @sql = sql
          @scanner = StringScanner.new(sql)
          @pg = system == 'postgresql'
          @mysql = %w[mysql mariadb].include?(system)
          @mssql = system == 'microsoft.sql_server'
          @oracle = system == 'oracle.db'
        end

        # @return [Integer, nil] insertion offset or nil for an unsafe or duplicate comment
        def position(append, prepared)
          return unless @sql.match?(/[^\s;]/)

          @scanner.skip(/\s*/)
          start = @scanner.pos
          escape = @scanner.peek(1) == '{'
          return if @pg && escape

          append ||= @scanner.match?(/CALL[\s(]/i) || (@pg && @sql.include?('/*+')) ||
                     (@mysql && escape) || (@mssql && (prepared || escape))
          if @scanner.skip(%r{/\*})
            return unless block_end
            return if marker?(start)

            @scanner.pos = start
          end
          return start unless append || @sql.match?(%r{\*/\s*(?:;\s*)?\z})

          offset = append_offset
          return unless offset

          append ? offset : start
        end

        private

        def marker?(start)
          MARKER.match?(@sql.byteslice(start...@scanner.pos))
        end

        def append_offset
          until @scanner.eos?
            # A semicolon consumed by a line comment is never a statement delimiter.
            return @scanner.pos if @scanner.match?(/;\s*\z/)

            if @scanner.skip(%r{/\*})
              start = @scanner.pos - 2
              return unless block_end
              return if @scanner.match?(/\s*(?:;\s*)?\z/) && marker?(start)
            elsif @scanner.skip(@mysql ? /--(?=[\x00-\x20]|\z)|#/ : /--/)
              return unless @scanner.skip_until(@mysql ? /\n/ : /[\r\n]/)
            elsif @pg && @scanner.scan(/\$(?:[[:alpha:]_][[:alnum:]_]*)?\$/)
              return unless consume_until(@scanner.matched)
            elsif @pg && @scanner.skip(/[Ee]'/)
              return unless quoted?("'", escapes: true)
            elsif @oracle && @scanner.scan(/n?q'(\S)/i)
              return unless consume_until("#{ORACLE_END.fetch(@scanner[1], @scanner[1])}'")
            elsif @scanner.scan(/['"]/) || (@mysql && @scanner.scan('`')) || (@mssql && @scanner.scan('['))
              return unless quoted?(@scanner.matched == '[' ? ']' : @scanner.matched)
            else
              # Consume identifiers whole so an embedded $ cannot open a dollar quote.
              @scanner.skip(/[[:alpha:]_][[:alnum:]_$]*/) || @scanner.getch
            end
          end
          @scanner.pos
        end

        def consume_until(delimiter)
          offset = @sql.byteindex(delimiter, @scanner.pos)
          return false unless offset

          @scanner.pos = offset + delimiter.bytesize
        end

        def quoted?(delimiter, escapes: false)
          while (char = @scanner.getch)
            if char == delimiter
              return true unless @scanner.peek(1) == delimiter

              @scanner.getch
            elsif char == '\\'
              return false if @mysql && delimiter != '`'

              @scanner.getch if escapes
            end
          end
          false
        end

        def block_end
          return @scanner.skip_until(%r{\*/}) unless @pg || @mssql

          depth = 1
          while @scanner.skip_until(%r{/\*|\*/})
            if @scanner.matched == '*/'
              depth -= 1
              return true if depth.zero?
            else
              depth += 1
            end
          end
          false
        end
      end
    end
  end
end
