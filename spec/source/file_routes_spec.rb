require_relative "../support/source_tree"

RSpec.describe Codegraph::Source::Frameworks::FileRoutes do
  subject { graph.nodes.each_value.select { it[:kind] == :route }.to_h { [it[:name], targets(it[:id], :routes_to)] } }

  let(:graph) { build_graph("package.json" => { dependencies: { package => "1" } }.to_json, **sources) }

  context "with Next.js pages" do
    let(:package) { "next" }
    let(:sources) do
      {
        "pages/index.tsx" => "export default function Home() {}\n", "pages/orders/[id].tsx" => "export default function Order() {}\n",
        "pages/api/orders/index.ts" => "export default function handler(req, res) {}\n", "pages/_app.tsx" => "export default function App() {}\n", "pages/orders/helper.ts" => "export const help = 1;\n"
      }
    end

    it "reads a page or an API handler from each path, and nothing from Next's own files" do
      expect(subject).to eq(
        "PAGE /" => ["js:pages/index.tsx#Home"], "PAGE /orders/:id" => ["js:pages/orders/[id].tsx#Order"], "ANY /api/orders" => ["js:pages/api/orders/index.ts#handler"]
      )
    end
  end

  context "with Remix's flat routes" do
    let(:package) { "@remix-run/react" }
    let(:sources) do
      {
        "app/routes/_shop.orders.$id.tsx" => "export async function loader() {}\nexport async function action() {}\nexport default function Order() {}\n",
        "app/routes/files.$.tsx" => "export async function loader() {}\n"
      }
    end

    it "leaves out layouts, and gives the loader and the action their verbs" do
      expect(subject).to eq(
        "PAGE /orders/:id" => ["js:app/routes/_shop.orders.$id.tsx#Order", "js:app/routes/_shop.orders.$id.tsx#loader"],
        "GET /orders/:id" => ["js:app/routes/_shop.orders.$id.tsx#loader"],
        "POST|PUT|PATCH|DELETE /orders/:id" => ["js:app/routes/_shop.orders.$id.tsx#action"],
        "GET /files/*" => ["js:app/routes/files.$.tsx#loader"]
      )
    end
  end

  context "with Astro" do
    let(:package) { "astro" }
    let(:sources) { { "src/pages/orders/[id].astro" => "---\nconst a = 1;\n---\n<p>x</p>\n", "src/pages/api/orders.ts" => "export const GET = () => {};\n" } }

    it "tells pages from endpoints" do
      expect(subject.keys).to contain_exactly("PAGE /orders/:id", "GET /api/orders")
      expect(subject["GET /api/orders"]).to eq ["js:src/pages/api/orders.ts#GET"]
    end
  end

  context "with a package.json that isn't JSON" do
    let(:package) { "next" }
    let(:sources) { { "package.json" => "{", "pages/index.tsx" => "export default function Home() {}\n" } }

    it { is_expected.to be_empty }
  end
end
