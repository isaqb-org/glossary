# Exports the glossary as data (issue #275): every term, every reference, the links between them and the
# pictures of the definitions.
#
#   build/glossary.json
#
# isaqb.org builds a page per term and reference and the glossary graph from this file. A release publishes
# the build folder, so the file is at https://public.isaqb.org/glossary/glossary.json.
# Its structure is an interface to the site: raise FORMAT when a field changes its meaning or goes away.
#
# extensions/glossary-generators.rb calls the export before the first render. Any error aborts the build:
# a link without target, two terms with the same address, a term that takes an address the site needs,
# a picture the site cannot publish.
#
# Run standalone to write the file without a full build (requires the asciidoctor gem):
#   ruby extensions/glossary-export.rb [output file]
require 'json'
require 'cgi/escape'
require 'fileutils'

module ISAQB
  module Glossary
    class Error < StandardError; end unless const_defined? :Error

    module Export
      FORMAT = 2
      ROOT = File.expand_path '..', __dir__
      TERMS_DIR = File.join ROOT, 'docs', '1-terms'
      REFERENCES = File.join ROOT, 'docs', '8-references', 'references.adoc'
      TOPICS_JSON = File.join ROOT, 'topics', 'glossary-topics.json'
      OUTPUT = File.join ROOT, 'build', 'glossary.json'
      # The pictures of the definitions. The export carries their content: the site publishes them itself,
      # because a page of isaqb.org loads nothing from another server, and public.isaqb.org is one.
      IMAGES_DIR = File.join ROOT, 'docs', 'images'
      # the name becomes part of an address of the site
      IMAGE_NAME = %r{\A[A-Za-z0-9_-]+(?:[./][A-Za-z0-9_-]+)*\.(?:gif|jpe?g|png|svg|webp)\z}
      IMAGE_LIMIT = 1_000_000 # bytes
      # An SVG file is a document: opened at its own address, it could run a script or load from another server.
      # So it is a plain drawing, and the export reads every tag of it: what the rules below do not know is refused.
      # The site checks the same rules (src/lib/schemas/pictures.mjs there): change them in both places.
      SVG_ELEMENTS = %w[svg g defs symbol use title desc rect circle ellipse line polyline polygon path text tspan textPath
                        linearGradient radialGradient stop pattern clipPath mask marker style].freeze
      SVG_NAME = /[A-Za-z_][A-Za-z0-9_.-]*(?::[A-Za-z_][A-Za-z0-9_.-]*)?/
      SVG_ATTRIBUTE = /[ \t\r\n]+(#{SVG_NAME})[ \t\r\n]*=[ \t\r\n]*(?:"([^"<]*)"|'([^'<]*)')/
      # a comment, a CDATA section, the XML declaration, a DOCTYPE without definitions of its own, an end tag, a start tag
      SVG_TOKEN = %r{\G(?:<!--(?:(?!--).)*-->|<!\[CDATA\[(?<cdata>.*?)\]\]>|<\?xml[ \t\r\n][^?]*\?>|<!DOCTYPE[^\[<>]*>|</(?<end>#{SVG_NAME})[ \t\r\n]*>|<(?<start>#{SVG_NAME})(?<attributes>(?:#{SVG_ATTRIBUTE})*)[ \t\r\n]*(?<empty>/?)>)}m
      # a character written as a code could spell what the rules look for
      SVG_CODED = /\\|&#/
      SVG_ADDRESS = %r{url\((?![ \t\r\n\f]*["']?#)|//}i
      SVG_UNREADABLE = 'holds markup that cannot be checked'
      SVG_OUTSIDE = 'refers to something outside the file'

      LANGUAGES = %w[EN DE].freeze
      # addresses below /glossary/ that the site needs itself
      RESERVED_IDS = %w[graph references].freeze
      VALID_ID = /\A[a-z0-9]+(-[a-z0-9]+)*\z/
      # terms that no topic lists
      OTHER_TOPIC = { 'id' => 'other', 'name' => { 'en' => 'Other terms', 'de' => 'Weitere Begriffe' } }.freeze
      SUMMARY_LENGTH = 190

      module_function

      def write version: nil, output: OUTPUT
        data = export version
        FileUtils.mkdir_p File.dirname(output)
        File.write output, JSON.pretty_generate(data, indent: ' ') + "\n", encoding: 'UTF-8'
        data
      end

      def export version = nil
        require 'asciidoctor'
        terms = read_terms
        references, aliases = read_references
        check_ids terms, references

        targets = {}
        terms.each { |term| targets[term[:anchor]] = [:term, term] }
        references.each { |ref| targets[ref[:anchor]] = [:reference, ref] }
        aliases.each { |from, to| targets[from] = targets[to] if targets[to] }

        dangling = []
        terms.each do |term|
          term[:links] = []
          term[:cites] = []
          term[:images] = []
          term[:definition] = term[:body].to_h do |lang, body|
            [lang, resolve_links(html_of(body, term), lang, targets, term, dangling)]
          end
        end
        references.each { |ref| ref[:text] = resolve_links inline_html(ref[:raw]), 'EN', targets, ref, dangling }
        unless dangling.empty?
          raise Error, "links without target (a term or a reference with this anchor does not exist):\n  #{dangling.uniq.join "\n  "}"
        end

        topics, proposed = assign_topics terms
        {
          'format' => FORMAT,
          'version' => (version || ENV['RELEASE_VERSION'] || 'LocalBuild').to_s,
          'generated' => Time.now.utc.strftime('%Y-%m-%d'),
          'languages' => LANGUAGES.map(&:downcase),
          'topicsProposed' => proposed,
          'topics' => topics,
          'terms' => terms.map { |term| term_entry term },
          'references' => references.map { |ref| ref.slice(:id, :anchor, :label, :text, :url).transform_keys(&:to_s) },
          'images' => images_of(terms)
        }
      end

      # Every picture that a definition shows, once, with its content as Base64: the site writes its files from it.
      def images_of terms
        terms.flat_map { |term| term[:images] }.uniq.sort.map do |name|
          { 'file' => name, 'data' => [File.binread(File.join(IMAGES_DIR, name))].pack('m0') }
        end
      end

      def term_entry term
        en = term[:title]['EN']
        de = term[:title]['DE'] || en
        html = { 'en' => term[:definition]['EN'], 'de' => term[:definition]['DE'] || term[:definition]['EN'] }
        {
          'id' => term[:id], 'anchor' => term[:anchor], 'topic' => term[:topic],
          'name' => { 'en' => en, 'de' => de },
          # the name of a quality attribute without the words that all of them share
          'short' => { 'en' => en.sub(/\s+Quality Attribute\z/, ''), 'de' => de.sub(/\AQualitätsmerkmal\s+/, '') },
          'definition' => html,
          'summary' => html.transform_values { |text| summary text },
          'links' => term[:links].uniq.sort, 'cites' => term[:cites].uniq.sort,
          'source' => term[:file]
        }
      end


      # ------------------------------------------------------------------ reading the sources

      # A term file has an anchor ([#term-blackbox]) and per language a caption (==== Black Box) with the
      # definition below it. The lines of a language are those the build includes with tags=**;XX;!*
      def read_terms
        terms = Dir.glob('**/term*.{ad,adoc,asciidoc}', base: TERMS_DIR).sort.filter_map do |path|
          file = File.join 'docs', '1-terms', path
          content = File.read File.join(TERMS_DIR, path), encoding: 'UTF-8'
          anchor = content[/^\[#([^\],]+)\]/, 1]
          raise Error, "#{file} has no anchor like [#term-name] in a line of its own" unless anchor

          term = { anchor: anchor, id: anchor.sub(/\Aterm-/, '').downcase, file: file, title: {}, body: {} }
          LANGUAGES.each do |lang|
            lines = lines_of content, lang
            caption = lines.index { |line| line.start_with? '==== ' }
            body = caption ? lines[(caption + 1)..].join("\n").strip : ''
            next if body.empty?

            # the caption is exported as plain text: \' keeps Asciidoctor from curling the apostrophe
            term[:title][lang] = lines[caption].sub(/\A====\s+/, '').strip.gsub(/\s{2,}/, ' ').gsub("\\'") { "'" }
            term[:body][lang] = body
          end
          next term if term[:title]['EN']

          warn "glossary export: #{file} has no English caption with a definition, it is left out"
        end
        raise Error, "no term files found in #{TERMS_DIR}" if terms.empty?

        terms.each_with_index.sort_by { |term, index| [term[:title]['EN'].downcase, index] }.map(&:first)
      end

      def lines_of content, lang
        open = []
        content.each_line(chomp: true).select do |line|
          if (tag = line[%r{\A// *tag::(\w+)\[\]}, 1])
            open.push tag
            next false
          elsif line.match? %r{\A// *end::\w+\[\]}
            open.pop
            next false
          end
          open.empty? || open.last == lang
        end
      end

      # The bibliography is a list of "- [[[anchor, label]]] text", the text may go on in the next lines.
      # An entry that only says "See <<other>>" is a second name of that entry.
      def read_references
        entries = []
        current = nil
        File.foreach REFERENCES, chomp: true, encoding: 'UTF-8' do |line|
          text = line.strip
          if (match = line.match(/\A- \[\[\[\s*([^,\]]+?)\s*(?:,\s*([^\]]+?))?\s*\]\]\]\s*(.*)\z/))
            current = { anchor: match[1], label: (match[2] || match[1]).strip, raw: [match[3]] }
            entries << current
          elsif text.empty? || text.start_with?('**')
            current = nil
          elsif current && !text.start_with?('//', '=', '[')
            current[:raw] << text
          end
        end
        raise Error, "no references found in #{REFERENCES}" if entries.empty?

        aliases = {}
        references = entries.reject do |entry|
          entry[:raw] = entry[:raw].join(' ').strip
          entry[:id] = entry[:anchor].sub(/\Aref-/, '').downcase
          entry[:url] = entry[:raw][%r{https?://[^\s>\]\[]+}]&.sub(/[.,)]+\z/, '')
          entry[:file] = 'docs/8-references/references.adoc'
          target = entry[:raw][/\ASee <<([^,>]+)>>\.?\z/, 1]
          aliases[entry[:anchor]] = target if target
        end
        [references, aliases]
      end

      def check_ids terms, references
        problems = []
        { 'term' => terms, 'reference' => references }.each do |kind, entries|
          entries.each do |entry|
            problems << "#{entry[:file]}: the anchor #{entry[:anchor]} gives the address \"#{entry[:id]}\", allowed are letters, digits and single hyphens" unless entry[:id].match? VALID_ID
          end
          entries.group_by { |entry| entry[:id] }.each do |id, same|
            problems << "#{same.size} #{kind}s have the address \"#{id}\": #{same.map { |entry| entry[:anchor] }.join ', '}" if same.size > 1
          end
        end
        terms.each do |term|
          problems << "#{term[:file]}: the site needs the address \"#{term[:id]}\" itself" if RESERVED_IDS.include?(term[:id]) || term[:id].start_with?('ref-')
        end
        raise Error, "term and reference addresses:\n  #{problems.join "\n  "}" unless problems.empty?
      end

      # topics/glossary-topics.json lists the terms of every topic by their address. A term that no topic lists
      # is still exported, in a topic of its own, so that a new term never stops the build.
      def assign_topics terms
        doc = JSON.parse File.read(TOPICS_JSON, encoding: 'UTF-8')
        topic_of = {}
        twice = []
        topics = doc.fetch('topics').map do |id, topic|
          topic.fetch('terms').each do |term_id|
            twice << "#{term_id} (#{topic_of[term_id]}, #{id})" if topic_of[term_id]
            topic_of[term_id] ||= id
          end
          { 'id' => id, 'name' => { 'en' => topic.fetch('en'), 'de' => topic.fetch('de') } }
        end
        raise Error, "#{TOPICS_JSON} lists terms in two topics: #{twice.join ', '}" unless twice.empty?

        terms.each { |term| term[:topic] = topic_of[term[:id]] || OTHER_TOPIC['id'] }
        without = terms.select { |term| term[:topic] == OTHER_TOPIC['id'] }.map { |term| term[:id] }
        unless without.empty?
          topics << OTHER_TOPIC
          warn "glossary export: no topic in topics/glossary-topics.json for #{without.join ', '}"
        end
        unknown = topic_of.keys - terms.map { |term| term[:id] }
        warn "glossary export: topics/glossary-topics.json lists terms that do not exist: #{unknown.join ', '}" unless unknown.empty?
        [topics, doc['proposed'] != false]
      rescue JSON::ParserError, KeyError => e
        raise Error, "#{TOPICS_JSON} is not usable: #{e.message.lines.first.strip}"
      end


      # ------------------------------------------------------------------ AsciiDoc to HTML

      # Asciidoctor reads the definition, the export writes a small set of plain elements from it:
      # p, ul, ol, dl, blockquote, aside, pre, figure, table, a, and what Asciidoctor makes of inline markup.
      def html_of source, owner
        html = blocks_html Asciidoctor.load(source, safe: :safe).blocks, owner
        # every other way to show a picture gives it an address, and the site shows no picture from an address
        if html.match?(/<img(?![^>]*\sdata-image=)/)
          raise Error, "#{owner[:file]}: a picture is exported only from a line of its own, image::file[], not from inside a line or a table"
        end

        html
      end

      # the text of a list item: only inline markup, "F. Bachmann" at its start is no list
      def inline_html source
        @inline ||= Asciidoctor.load '', safe: :safe
        Asciidoctor::Block.new(@inline, :paragraph, source: source, subs: :default).content
      end

      def blocks_html blocks, owner
        blocks.map { |block| block_html block, owner }.join
      end

      def block_html block, owner
        title = block.title? ? block.title : nil
        heading = title ? "<p><strong>#{title}</strong></p>" : ''
        inner = -> { block.blocks.empty? ? "<p>#{block.content}</p>" : blocks_html(block.blocks, owner) }
        case block.context
        when :paragraph then "#{heading}<p>#{block.content}</p>"
        when :ulist, :olist
          tag = block.context == :ulist ? 'ul' : 'ol'
          "#{heading}<#{tag}>#{block.items.map { |item| "<li>#{item.text if item.text?}#{blocks_html item.blocks, owner}</li>" }.join}</#{tag}>"
        when :dlist
          entries = block.items.map do |names, text|
            "#{names.map { |name| "<dt>#{name.text}</dt>" }.join}" \
              "#{"<dd>#{text.text if text.text?}#{blocks_html text.blocks, owner}</dd>" if text}"
          end
          "#{heading}<dl>#{entries.join}</dl>"
        when :admonition then "<aside class=\"#{block.attr 'name'}\">#{heading}#{inner.call}</aside>"
        when :example, :quote, :verse
          source = [block.attr('attribution'), block.attr('citetitle')].compact.join ', '
          "#{heading}<blockquote>#{inner.call}#{"<p>#{source}</p>" unless source.empty?}</blockquote>"
        when :listing, :literal then "#{heading}<pre>#{block.content}</pre>"
        when :image
          name = image_name block.attr('target').to_s, owner
          # a figure without a text of its own is described by its title, not by its file name
          alt = block.attr('alt') == block.attr('default-alt') && title ? title.gsub(/<[^>]+>/, '') : block.attr('alt').to_s
          "<figure><img data-image=\"#{name}\" alt=\"#{CGI.escapeHTML CGI.unescapeHTML(alt)}\" loading=\"lazy\">" \
            "#{"<figcaption>#{title}</figcaption>" if title}</figure>"
        when :table then table_html block, title
        when :open, :sidebar, :preamble, :section then "#{heading}#{blocks_html block.blocks, owner}"
        when :floating_title then "<p><strong>#{block.title}</strong></p>"
        when :thematic_break then '<hr>'
        when :page_break then ''
        when :pass then block.content.to_s
        else
          warn "glossary export: #{owner[:file]} has a block of the kind \"#{block.context}\", it is exported as Asciidoctor writes it"
          block.convert.to_s
        end
      end

      # The picture of a definition: a file below docs/images that the site can publish under its name.
      # The definition names it only, the site adds the address.
      def image_name target, owner
        path = File.join IMAGES_DIR, target
        problem =
          if target.match?(%r{\A(?:[a-z][a-z0-9+.-]*:|//)}i) then 'is on another server'
          elsif !target.match?(IMAGE_NAME)
            'has a name that cannot be part of an address: allowed are letters, digits, ".", "_", "-" and "/", and the ending in small letters'
          elsif !File.file?(path) then 'does not exist'
          elsif File.size(path) > IMAGE_LIMIT then "is larger than #{IMAGE_LIMIT / 1_000_000} MB"
          elsif target.end_with?('.svg') then svg_problem path
          end
        if problem
          raise Error, "#{owner[:file]}: the picture \"#{target}\" #{problem}. " \
                       'A definition shows a GIF, JPEG, PNG, SVG or WebP file below docs/images.'
        end

        owner[:images] << target
        target
      end

      # What the site would refuse in an SVG file, or nil.
      def svg_problem path
        svg = File.read path, encoding: 'UTF-8'
        return 'is no SVG file' unless svg.valid_encoding?

        svg = svg.delete_prefix "\uFEFF"
        root = style = false
        at = 0
        while (open = svg.index('<', at))
          problem = style && svg_style_problem(svg[at...open])
          return problem if problem

          token = SVG_TOKEN.match(svg, open) or return SVG_UNREADABLE
          if token[:start]
            element = token[:start].split(':').last
            return 'is no SVG file' unless root || element == 'svg'
            return "holds the element \"#{element}\", which is not part of a plain drawing" unless SVG_ELEMENTS.include? element

            root = true
            token[:attributes].scan(SVG_ATTRIBUTE) do |name, double, single|
              problem = svg_attribute_problem name, double || single
              return problem if problem
            end
            style = element == 'style' && token[:empty].empty?
          elsif token[:end]
            style = false if token[:end].split(':').last == 'style'
          elsif token[:cdata] && style
            problem = svg_style_problem token[:cdata]
            return problem if problem
          end
          at = token.end 0
        end
        'is no SVG file' unless root
      end

      def svg_attribute_problem name, value
        attribute = name.split(':').last.downcase
        return 'holds an event handler, an attribute like onclick' if attribute.start_with? 'on'
        return SVG_UNREADABLE if value.match? SVG_CODED
        return SVG_OUTSIDE if attribute == 'base' || (%w[href src].include?(attribute) && !value.start_with?('#'))

        # the name of a namespace is an address that nothing loads
        value = value.delete '/' if name.match?(/\Axmlns(?::|\z)/)
        SVG_OUTSIDE if value.match? SVG_ADDRESS
      end

      # the text of a style element
      def svg_style_problem text
        return SVG_UNREADABLE if text.match? SVG_CODED

        SVG_OUTSIDE if text.match?(/@import/i) || text.match?(SVG_ADDRESS)
      end

      def table_html table, title
        part = lambda do |rows, tag, cell_tag|
          next '' if rows.empty?

          "<#{tag}>#{rows.map { |row| "<tr>#{row.map { |cell| cell_html cell, cell_tag }.join}</tr>" }.join}</#{tag}>"
        end
        "<table>#{"<caption>#{title}</caption>" if title}" \
          "#{part.call table.rows.head, 'thead', 'th'}#{part.call table.rows.body, 'tbody', 'td'}#{part.call table.rows.foot, 'tfoot', 'td'}</table>"
      end

      def cell_html cell, tag
        tag = 'th' if cell.style == :header
        span = "#{" colspan=\"#{cell.colspan}\"" if cell.colspan.to_i > 1}#{" rowspan=\"#{cell.rowspan}\"" if cell.rowspan.to_i > 1}"
        content = cell.style == :asciidoc ? cell.content.to_s : cell.text.to_s
        "<#{tag}#{span}>#{content}</#{tag}>"
      end

      # A link to a term or a reference names its target and has no address: the site adds the address.
      # A link without words of its own gets the name of its target. A link to the entry itself loses the link.
      def resolve_links html, lang, targets, owner, dangling
        html = html.gsub(%r{<a href="#([^"]+)">(.*?)</a>}m) do
          anchor = Regexp.last_match 1
          words = Regexp.last_match 2
          kind, target = targets[anchor]
          unless target
            dangling << "#{owner[:file]} (#{owner[:anchor]}): <<#{anchor}>>"
            next words
          end
          if words == "[#{anchor}]"
            words = CGI.escapeHTML(kind == :term ? target[:title][lang] || target[:title]['EN'] : target[:label])
          end
          next words if target.equal? owner

          if kind == :term
            owner[:links]&.push target[:id]
            "<a data-term=\"#{target[:id]}\">#{words}</a>"
          else
            owner[:cites]&.push target[:id]
            "<a data-ref=\"#{target[:id]}\">#{words}</a>"
          end
        end
        # a link to another site: an address that stands for itself is shown without its scheme
        html.gsub(%r{<a href="(https?://[^"]+)"( class="bare")?[^>]*>(.*?)</a>}m) do
          address = Regexp.last_match 1
          words = Regexp.last_match(2) ? address.sub(%r{\Ahttps?://(www\.)?}, '').sub(%r{/\z}, '') : Regexp.last_match(3)
          "<a href=\"#{address}\" rel=\"noopener\" class=\"ext\">#{words}</a>"
        end
      end

      # the first paragraph as plain text, for lists and the graph
      def summary html
        text = CGI.unescapeHTML(html.split('</p>').first.to_s.gsub(/<[^>]+>/, '')).gsub(/\s+/, ' ').strip
        return text if text.length <= SUMMARY_LENGTH

        "#{text[0, SUMMARY_LENGTH].sub(/\s+\S*\z/, '').sub(/[,;:]\z/, '')} …"
      end
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  begin
    output = ARGV[0] ? File.expand_path(ARGV[0]) : ISAQB::Glossary::Export::OUTPUT
    data = ISAQB::Glossary::Export.write output: output
    puts "#{output}: #{data['terms'].size} terms, #{data['references'].size} references, #{data['images'].size} pictures"
  rescue ISAQB::Glossary::Error => e
    abort "extensions/glossary-export.rb: #{e.message}"
  end
end
