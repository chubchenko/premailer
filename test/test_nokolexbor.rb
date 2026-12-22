# frozen_string_literal: true
require __dir__ + '/helper'

# What lexbor does differently from the libraries behind the other adapters
class TestNokolexbor < Premailer::TestCase
  XHTML = '<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Strict//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd">'
  HTML4 = '<!DOCTYPE html PUBLIC "-//W3C//DTD HTML 4.01//EN" "http://www.w3.org/TR/html4/strict.dtd">'

  def test_keeps_the_doctype
    [XHTML, HTML4, '<!DOCTYPE html>'].each do |doctype|
      pm = premailer("#{doctype}<p>a</p>")
      assert_operator pm.to_s, :start_with?, "#{doctype}<html"
      assert_operator pm.to_inline_css, :start_with?, "#{doctype}<html"
    end
    assert_operator inline("<!-- a -->\n#{XHTML}<p>a</p>"), :start_with?, "<!-- a -->#{XHTML}<html"
    assert_operator inline('<p>a</p>'), :start_with?, '<html'
  end

  def test_closes_void_elements_in_xhtml_only
    body = %(<!-- <br> --><p title="a > <br>">a<br>b<img src="a.png" alt=">"></p><script>"<br>"</script>)
    closed = %(<!-- <br> --><p title="a > <br>">a<br />b<img src="a.png" alt=">" /></p><script>"<br>"</script>)
    assert_includes premailer("#{XHTML}<body>#{body}").to_s, "<body>#{closed}</body>"
    assert_includes premailer("#{HTML4}<body>#{body}").to_s, "<body>#{body}</body>"
  end

  def test_decodes_input
    html = "<p>h\u00E9</p>"
    [
      html, html.b, "\uFEFF#{html}", html.encode('ISO-8859-1'), html.encode('UTF-16LE'),
      html.encode('ISO-8859-1').b, html.encode('ISO-8859-1').force_encoding('UTF-8')
    ].each do |input|
      assert_equal "<html><head></head><body><p>h\u00E9</p></body></html>", inline(input)
    end
    assert_includes inline(html.encode('ISO-8859-2').b, input_encoding: 'ISO-8859-2'), html
    assert_includes inline("<meta charset='iso-8859-2'><p>\u0159</p>".encode('ISO-8859-2').b), "<p>\u0159</p>"
    assert_includes inline("<meta charset='nope'>#{html}".encode('ISO-8859-1').b), html
  end

  def test_does_not_modify_input
    input = "<p>&#8217;h\u00E9</p>".b.freeze
    assert_includes inline(input, replace_html_entities: true), "<p>'h\u00E9</p>"
    assert_equal Encoding::BINARY, input.encoding
  end

  def test_output_encoding
    html = inline("<p>h\u00E9\u{1F600}</p>", output_encoding: 'US-ASCII')
    assert_includes html, '<p>h&#233;&#128512;</p>'
    assert_equal Encoding::US_ASCII, html.encoding
  end

  def test_selectors_lexbor_does_not_support
    html = '<style>p:contains("b") { color: red } p:nope { color: blue } i { color: green }</style><p>a</p><p>b</p><i>c</i>'
    assert_includes inline(html), '<p>a</p><p style="color: red;">b</p><i style="color: green;">c</i>'
  end

  def test_fragment
    html = '<style>p { color: red } a:hover { color: blue }</style><!-- c --><p class="a">a</p>'
    result = inline(html, html_fragment: true, remove_comments: true, remove_classes: true)
    assert_match(/\A<p style="color: red;">a<\/p><style>.*a:hover.*<\/style>\z/m, result)
  end

  def test_remove_ids
    result = inline('<a href="#x">a</a><p id="x">b</p><p id="y">c</p>', remove_ids: true)
    hash = Digest::SHA256.hexdigest('x')
    assert_includes result, %(<a href="##{hash}">a</a><p id="#{hash}">b</p><p>c</p>)
  end

  def test_cleanup
    pm = premailer('<p>a</p>')
    pm.to_inline_css
    pm.cleanup!
    assert_nil pm.processed_doc
  end

  private

  def premailer(html, options = {})
    Premailer.new(html, { with_html_string: true, adapter: :nokolexbor }.merge(options))
  end

  def inline(html, options = {})
    premailer(html, options).to_inline_css
  end
end
