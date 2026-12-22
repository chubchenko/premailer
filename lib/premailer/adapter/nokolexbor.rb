# frozen_string_literal: true
require 'nokolexbor'

class Premailer
  module Adapter
    # Nokolexbor adapter, backed by the lexbor HTML5 engine.
    #
    # Documents are parsed and serialized as HTML5, like in the nokogumbo adapter. The CSS folding,
    # which does not depend on the HTML library, is shared with the nokogiri adapter.
    module Nokolexbor
      include Adapter::Nokogiri

      # The doctype, after any leading comments
      DOCTYPE = /\A((?:\s|<!--.*?-->)*)(<!doctype[^>]*>)/im
      META_CHARSET = /<meta\s[^>]*?charset\s*=\s*["']?\s*([\w:.-]+)/i
      VOID_ELEMENTS = ['area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'source', 'track', 'wbr'].to_set.freeze
      # Comments and raw text, or else a tag with its name captured
      MARKUP = /<!--.*?-->|<(script|style|xmp|iframe|noembed|noframes)\b.*?<\/\1>|<([a-z][^\s>]*)(?>[^>"]+|"[^"]*")*>/m
      BYTE_ORDER_MARK = "\uFEFF"

      # Merge CSS into the HTML document.
      #
      # @return [String] an HTML.
      def to_inline_css
        doc = @processed_doc
        @unmergable_rules = CssParser::Parser.new

        rules_by_node = match_css_rules(doc)

        doc.css("script").remove if @options[:remove_scripts]

        # Elements sharing the same matched rule sets fold to the same result
        fold_cache = {}
        rules_by_node.each do |el, rules|
          name = el.name
          related = name if @options[:css_to_attributes] && Premailer::RELATED_ATTRIBUTES.key?(name)
          style, attributes = fold_cache[[related, *rules]] ||= fold_declarations(rules, related)

          el['style'] = style
          attributes&.each { |html_attr, value| el[html_attr] = value if el[html_attr].nil? }
        end

        write_unmergable_css_rules(doc, @unmergable_rules) unless @options[:drop_unmergeable_css_rules]

        doc.xpath('.//comment()').remove if @options[:remove_comments]
        doc.css('[class]').remove_attr('class') if @options[:remove_classes]
        hash_or_remove_ids(doc) if @options[:remove_ids]
        doc.css('[contenteditable]').remove_attr('contenteditable') if @options[:reset_contenteditable]

        serialize_html(doc, @options[:output_encoding])
      end

      # Gets the original HTML as a string.
      # @return [String] HTML.
      def to_s
        serialize_html(@doc)
      end

      # Check for an XHTML doctype
      def xhtml?
        @doctype.to_s.match?(/w3c\/\/\s*dtd\s+xhtml/i)
      end

      # Create a <tt>style</tt> element with un-mergable rules (e.g. <tt>:hover</tt>)
      # and write it into the <tt>head</tt>, or at the end of a fragment.
      #
      # @return [::Nokolexbor::Node] a document.
      def write_unmergable_css_rules(doc, unmergable_rules) # :nodoc:
        styles = unmergable_rules.to_s
        unless styles.empty?
          # the HTML5 parser gives every document a head
          parent = @options[:html_fragment] ? doc : doc.at_css('head')
          parent.add_child(doc.document.create_element("style", styles))
        end
        doc
      end

      # Load the HTML file and convert it into a Nokolexbor document.
      #
      # @return [::Nokolexbor::Node] a document.
      def load_html(input) # :nodoc:
        html = if @options[:with_html_string] || @options[:inline] || input.respond_to?(:read)
          input
        elsif @is_local_file
          @base_dir = File.dirname(input)
          File.read(input)
        else
          URI.parse(input).open
        end
        html = html.read if html.respond_to?(:read)
        return nil unless html

        html = to_utf8(html)
        HTML_ENTITIES.each { |entity, replacement| html = html.gsub(entity, replacement) } if @options[:replace_html_entities] == true

        return ::Nokolexbor::DocumentFragment.parse(html) if @options[:html_fragment]

        # lexbor serializes every doctype as <!DOCTYPE html>, keep the original to write it back
        @doctype = html[DOCTYPE, 2]
        ::Nokolexbor::HTML(html)
      end

      private

      # Find the rule sets that apply to each element.
      #
      # @return [Hash{::Nokolexbor::Node => Array<CssParser::RuleSet>}]
      def match_css_rules(doc)
        rules_by_node = {}

        # Give all styles already in style attributes a specificity of 1000
        # per http://www.w3.org/TR/CSS21/cascade.html#specificity
        inline_rule_sets = Hash.new { |cache, style| cache[style] = build_rule_set(style, 1000) }
        doc.css('[style]').each { |el| rules_by_node[el] = [inline_rule_sets[el['style']]].compact }

        tokens_in_doc = collect_tokens(doc)

        @css_parser.each_selector(:all) do |selector, declaration, specificity, media_types|
          selector = selector.gsub(/:link(\s*)+/i, '\1')
          # Convert element names to lower case
          selector.gsub!(/(\s|^)(\w+)/) { $1 + $2.downcase }

          # Save un-mergable rules separately
          if Premailer.media_query?(media_types) || Premailer::RE_UNMERGABLE_SELECTORS.match?(selector)
            @unmergable_rules.add_rule_set!(CssParser::RuleSet.new(selectors: selector, block: declaration), media_types) unless @options[:preserve_styles]
            next
          end

          begin
            if @options[:preserve_reset] && Premailer::RE_RESET_SELECTORS.match?(selector)
              # this is in place to preserve the MailChimp CSS reset: http://github.com/mailchimp/Email-Blueprints/
              @unmergable_rules.add_rule_set!(CssParser::RuleSet.new(selectors: selector, block: declaration))
            end

            next unless selector_can_match?(selector, tokens_in_doc)

            elements = search_css(doc, selector).reject { |el| el.name == 'head' || el.parent.name == 'head' }
            next if elements.empty?

            # Elements are enrolled before the rule is built, so they get style=""
            # when their only rule is invalid, like in the other adapters
            matched = elements.map { |el| rules_by_node[el] ||= [] }
            rule_set = build_rule_set(declaration, specificity)
            matched.each { |rules| rules << rule_set } if rule_set
          rescue ::Nokogiri::SyntaxError, ::Nokolexbor::Lexbor::Error, ::Nokolexbor::XPath::SyntaxError, RuntimeError, ArgumentError
            warn "CSS syntax error with selector: #{selector}" if @options[:verbose]
          end
        end

        rules_by_node
      end

      # Selectors lexbor does not support, e.g. Nokogiri's <tt>:contains()</tt> or <tt>[@attribute]</tt>,
      # go through Nokogiri's translation to XPath.
      def search_css(doc, selector)
        doc.css(selector)
      rescue ::Nokolexbor::Lexbor::Error
        doc.nokogiri_css(selector)
      end

      # The names a selector can refer to, see #selector_can_match?
      def collect_tokens(doc)
        tokens = { classes: Set.new, ids: Set.new, attrs: Set.new, types: Set.new }
        doc.css('*').each do |el|
          tokens[:types] << el.name.downcase
          el.attrs.each do |name, value|
            tokens[:attrs] << name
            case name
            when 'class' then tokens[:classes].merge(value.split)
            when 'id' then tokens[:ids] << value
            end
          end
        end
        tokens
      end

      # Hash the ids that are the target of a link, delete the others.
      def hash_or_remove_ids(doc)
        targets = doc.css('a[href^="#"]').to_set do |el|
          target = el['href'][1..]
          el['href'] = "##{Digest::SHA256.hexdigest(target)}"
          target
        end
        doc.css('[id]').each do |el|
          if targets.include?(el['id'])
            el['id'] = Digest::SHA256.hexdigest(el['id'])
          else
            el.remove_attr('id')
          end
        end
      end

      # lexbor only writes UTF-8 HTML5: write the original doctype back, close void elements in XHTML,
      # and write characters missing from the output encoding as numeric entities.
      def serialize_html(doc, encoding = nil)
        html = doc.to_html
        html = html.sub(DOCTYPE) { $1 + @doctype } if @doctype
        html = html.gsub(MARKUP) { |markup| VOID_ELEMENTS.include?($2) ? "#{markup.chop} />" : markup } if xhtml?
        return html unless encoding
        html.encode(encoding, fallback: ->(char) { "&##{char.ord};" })
      end

      # Decode the input using, in order: the input_encoding option, the string's own encoding,
      # UTF-8 when the bytes are valid, the encoding of the meta tag, and Windows-1252 like browsers do.
      def to_utf8(html)
        encoding = find_encoding(@options[:input_encoding])
        encoding ||= html.encoding unless [Encoding::UTF_8, Encoding::US_ASCII, Encoding::BINARY].include?(html.encoding)
        unless encoding
          utf8 = html.dup.force_encoding(Encoding::UTF_8)
          return utf8.delete_prefix(BYTE_ORDER_MARK) if utf8.valid_encoding?
          encoding = find_encoding(html.b[META_CHARSET, 1]) || Encoding::Windows_1252
        end

        html = html.dup.force_encoding(encoding)
        html = encoding == Encoding::UTF_8 ? html.scrub : html.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        html.delete_prefix(BYTE_ORDER_MARK)
      end

      # @return [Encoding, nil] nil when unknown or binary, which says nothing about the text
      def find_encoding(name)
        encoding = Encoding.find(name.to_s) unless name.to_s.empty?
        encoding unless encoding == Encoding::BINARY
      rescue ArgumentError
        nil
      end
    end
  end
end
