require_relative "../support/source_tree"

RSpec.describe Codegraph::JS::Modules do
  let(:root) { Dir.mktmpdir }

  after { FileUtils.rm_rf(root) }

  before { write_sources(root, files) }

  describe "#resolve" do
    subject { described_class.new(root).resolve("web/app.ts", spec) }

    {
      "a relative path" => ["./pay", {}, "web/pay.ts"],
      "a compiled file's name" => ["./pay.js", {}, "web/pay.ts"],
      "a query on the path" => ["./pay?raw", {}, "web/pay.ts"],
      "a tsconfig path" => ["~lib/pay", { "tsconfig.json" => "{\n  // shared\n  \"compilerOptions\": { \"paths\": { \"~lib/*\": [\"./lib/*\"], }, },\n}" }, "lib/pay.ts"],
      "a tsconfig path without a star" => ["pay", { "tsconfig.json" => '{"compilerOptions": {"paths": {"pay": ["./lib/pay.ts"]}}}' }, "lib/pay.ts"],
      "a tsconfig baseUrl" => ["lib/pay", { "tsconfig.json" => '{"compilerOptions": {"baseUrl": "."}}' }, "lib/pay.ts"],
      "a tsconfig that extends another" => ["~lib/pay", { "web/tsconfig.json" => '{"extends": "../base"}', "base.json" => '{"compilerOptions": {"paths": {"~lib/*": ["./lib/*"]}}}' }, "lib/pay.ts"],
      "tsconfigs that extend each other" => ["~lib/pay", { "tsconfig.json" => '{"extends": "./other.json"}', "other.json" => '{"extends": "./tsconfig.json"}' }, nil],
      "a package import" => ["#pay", { "web/package.json" => '{"imports": {"#pay": "./pay.js"}}' }, "web/pay.ts"],
      "a package import nobody declares" => ["#pay", {}, nil],
      "a workspace package's entry" => ["@shop/pay", { "packages/pay/package.json" => '{"name": "@shop/pay", "main": "dist/index.js"}', "packages/pay/src/index.ts" => "export {};" }, "packages/pay/src/index.ts"],
      "a workspace package without an entry" => ["@shop/pay", { "packages/pay/package.json" => '{"name": "@shop/pay"}', "packages/pay/index.ts" => "export {};" }, "packages/pay/index.ts"],
      "a workspace package's exports" => ["@shop/pay/card", { "packages/pay/package.json" => '{"name": "@shop/pay", "exports": {"./*": {"import": "./dist/*.js"}}}', "packages/pay/src/card.ts" => "export {};" }, "packages/pay/src/card.ts"],
      "a file inside a workspace package" => ["@shop/pay/card", { "packages/pay/package.json" => '{"name": "@shop/pay"}', "packages/pay/src/card.ts" => "export {};" }, "packages/pay/src/card.ts"],
      "a dependency that shares a local package's name" => ["pay", { "package.json" => '{"dependencies": {"pay": "^1.0"}}', "samples/pay/package.json" => '{"name": "pay"}', "samples/pay/index.ts" => "export {};" }, nil],
      "a dependency the workspaces hold" => ["pay", { "package.json" => '{"dependencies": {"pay": "^1.0"}, "workspaces": ["packages/*"]}', "packages/pay/package.json" => '{"name": "pay"}', "packages/pay/index.ts" => "export {};" }, "packages/pay/index.ts"],
      "a dependency pnpm's workspaces hold" => ["pay", { "package.json" => '{"dependencies": {"pay": "^1.0"}}', "pnpm-workspace.yaml" => "packages:\n  - 'packages/*'\n", "packages/pay/package.json" => '{"name": "pay"}', "packages/pay/index.ts" => "export {};" }, "packages/pay/index.ts"],
      "an unconfigured @/" => ["@/pay", { "web/src/pay.ts" => "export {};" }, "web/src/pay.ts"],
      "an unconfigured $lib/" => ["$lib/pay", { "src/lib/pay.ts" => "export {};" }, "src/lib/pay.ts"],
      "a broken package.json" => ["pay", { "package.json" => "{" }, nil],
      "nothing" => ["", {}, nil]
    }.each do |form, (spec, extra, expected)|
      context "with #{form}" do
        let(:spec) { spec }
        let(:files) { { "web/app.ts" => "export {};", "web/pay.ts" => "export {};", "lib/pay.ts" => "export {};", **extra } }

        it { is_expected.to eq expected }
      end
    end
  end

  describe "#files" do
    subject { described_class.new(root).files }

    let(:files) { { "tools/a.ts" => "export {};", "app/javascript/b.js" => "export {};", "dist/c.js" => "export {};", "node_modules/d/d.js" => "export {};", "vendor.js" => "x" * 7000 } }

    it "takes every script but built and minified ones" do
      expect(subject).to contain_exactly("tools/a.ts", "app/javascript/b.js")
    end

    context "when the project is a Rails app" do
      let(:files) { super().merge("config/application.rb" => "export {};") }

      it { is_expected.to eq ["app/javascript/b.js", "tools/a.ts"] }
    end
  end
end
