require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "garnet-ui/testing"
require "../src/garnet-ui-timeline"

alias TL = Garnet::UI::Timeline

def timeline_font : Garnet::Text::FontFamily
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
end
