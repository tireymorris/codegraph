require_relative "../support/source_tree"
require_relative "../../benchmark/runner"

RSpec.describe Codegraph::Benchmark::Runner do
  subject { described_class.new(names, **options).run }

  let(:names) { [] }
  let(:options) { { jobs: 1 } }
  let(:baseline) { File.join(home, "baseline.json") }
  let(:upstream) { File.join(home, "upstream") }

  let(:home) { Dir.mktmpdir }

  after { FileUtils.rm_rf(home) }

  before do
    stub_const("Codegraph::Benchmark::Project::HOME", File.join(home, "work"))
    stub_const("Codegraph::Benchmark::Runner::BASELINE", baseline)
    commit("def pay():\n    settle()\ndef settle(): pass\n")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("CI").and_return("true")
  end

  def git(*) = IO.popen(["git", "-C", upstream, "-c", "user.name=a", "-c", "user.email=a@example.com", *], &:read)

  def commit(source)
    write_sources(upstream, "a.py" => source)
    git("init", "-q")
    git("add", ".")
    git("commit", "-q", "--no-gpg-sign", "-m", "x")
    allow(YAML).to receive(:load_file).and_return("shop" => { "url" => upstream, "commit" => git("rev-parse", "HEAD").strip, "quick" => true }, "big" => { "url" => "nowhere", "commit" => "0" })
  end

  def accept = described_class.new([], update: true, jobs: 1).run

  it "asks for projects the baseline doesn't have to be added" do
    expect { expect(subject).to eq 0 }.to output(/\Ashop: .*not in the baseline yet.*Nothing is worse/m).to_stdout
  end

  context "when nothing changed since the baseline" do
    before { expect { accept }.to output.to_stdout }

    it "passes" do
      expect { expect(subject).to eq 0 }.to output(/Nothing is worse/).to_stdout
    end
  end

  context "when a link went missing since the baseline" do
    before do
      expect { accept }.to output.to_stdout
      commit("def pay(): pass\ndef settle(): pass\n")
    end

    it "fails, naming the link" do
      expect { expect(subject).to eq 1 }.to output(/lost .*py:a\.pay.*py:a\.settle.*Worse than the baseline: shop/m).to_stdout
    end
  end

  context "when a project can't be fetched" do
    let(:names) { ["big"] }

    it "fails, and says why" do
      expect { expect(subject).to eq 1 }.to output(/big: failed, /).to_stdout
    end
  end

  context "with a project that doesn't exist" do
    let(:names) { ["nope"] }

    it "stops" do
      expect { subject }.to raise_error(SystemExit).and output(/Unknown project: nope/).to_stderr
    end
  end
end
