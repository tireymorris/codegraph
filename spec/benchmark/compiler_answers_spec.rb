require_relative "../support/source_tree"
require_relative "../../benchmark/compiler_answers"

RSpec.describe Codegraph::Benchmark::CompilerAnswers do
  let(:root) { Dir.mktmpdir }

  after { FileUtils.rm_rf(root) }

  def field(number, value) = value.is_a?(Integer) ? [number << 3, value].pack("C*") : [(number << 3) | 2, value.bytesize].pack("C*") + value.b

  def occurrence(line, symbol, definition: false) = field(2, field(1, [line - 1, 0, 3].pack("C*")) + field(2, symbol) + field(3, definition ? 1 : 0))

  def document(file, *occurrences) = field(2, [field(1, file), *occurrences].sum("".b)).then { |bytes| bytes.bytesize < 130 ? bytes : long(field(1, file) + occurrences.sum("".b)) }

  def long(body) = [18, (body.bytesize & 127) | 128, body.bytesize >> 7].pack("C*") + body

  describe ".from_scip" do
    subject { described_class.from_scip(File.join(root, "index.scip"), root, **options) }

    let(:options) { {} }
    let(:definitions) { subject["definitions"].map { |name, file, *rest| [name, subject["files"][file], *rest] } }
    let(:uses) { subject["uses"].map { |definition, file, line| [definitions[definition].first, subject["files"][file], line] } }

    before do
      write_sources(root, sources)
      File.binwrite(File.join(root, "index.scip"), index)
    end

    context "with a TypeScript index" do
      let(:sources) { { "web/a.ts" => "export function pay() {}\n", "web/b.ts" => "import { pay } from './a';\npay();\n" } }
      let(:index) { document("a.ts", occurrence(1, "n 1 `a.ts`/pay().", definition: true)) + document("b.ts", occurrence(1, "n 1 `a.ts`/pay()."), occurrence(2, "n 1 `a.ts`/pay().")) }
      let(:options) { { prefix: "web/" } }

      it "keeps the call but not the import, under the folder the index was made in" do
        expect(definitions).to eq [["pay", "web/a.ts", 1, true]]
        expect(uses).to eq [["pay", "web/b.ts", 2]]
      end
    end

    context "with a Java index" do
      let(:sources) { { "Post.java" => "@Data\nclass Post {\n  Post() {}\n  String title;\n}\n", "Page.java" => "class Page {\n  Post one;\n  Post two = new Post();\n  String t = two.getTitle();\n}\n" } }
      let(:index) do
        document("Post.java", occurrence(3, "s Post#`<init>`().", definition: true), occurrence(1, "s Post#getTitle().", definition: true)) +
          document("Page.java", occurrence(2, "s Post#`<init>`()."), occurrence(3, "s Post#`<init>`()."), occurrence(4, "s Post#getTitle()."))
      end

      it "marks generated methods, and counts a constructor only where it's called" do
        expect(definitions).to eq [["Post", "Post.java", 3, true], ["getTitle", "Post.java", 1, true, true]]
        expect(uses).to eq [["Post", "Page.java", 3], ["getTitle", "Page.java", 4]]
      end
    end
  end

  describe ".read" do
    let(:path) { File.join(root, "answers.json.gz") }

    it "reads back what .write stored" do
      described_class.write(path, "files" => ["a.py"], "definitions" => [["pay", 0, 1, true]], "uses" => [[0, 0, 4]])
      graph = build_graph("a.py" => "def pay(): pass\n\ndef run():\n    pay()\n")

      expect(described_class.read(path).score(graph)).to include("uses" => 1, "found" => 1)
    end
  end
end
