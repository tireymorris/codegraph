require_relative "../support/source_tree"

RSpec.describe "Go" do
  subject(:graph) { build_graph(sources) }

  let(:sources) do
    {
      "go.mod" => "module example.com/shop\n\ngo 1.22\n",
      "store/store.go" => <<~GO,
        package store

        type Finder interface {
        	Find(id int) (*Order, error)
        }

        type Base struct{}

        func (b *Base) Close() {}

        type Store struct {
        	Base
        	orders map[string]*Order
        }

        func New() *Store { return &Store{} }

        func (s *Store) Find(id int) (*Order, error) {
        	s.Close()
        	return s.orders["x"], nil
        }

        type Order struct{ Total int }

        func (o *Order) Pay() { o.check() }

        func (o Order) check() {}
      GO
      "main.go" => <<~GO
        package main

        import (
        	"fmt"
        	db "example.com/shop/store"
        )

        type App struct{ finder db.Finder }

        func main() {
        	s := db.New()
        	order, err := s.Find(1)
        	order.Pay()
        	fmt.Println(err)
        	app := &App{finder: s}
        	app.run()
        }

        func (a *App) run() { a.finder.Find(2) }
      GO
    }
  end

  it "names definitions by package path" do
    expect(graph.node("go:store.Store#Find")).to include(kind: :method)
    expect(graph.node("go:store.Finder")).to include(kind: :interface)
  end

  it "resolves calls through constructors, multiple returns and struct fields" do
    expect(targets("go:main", :calls)).to contain_exactly("go:store.New", "go:store.Store#Find", "go:store.Order#Pay", "go:fmt.Println", "go:App#run")
    expect(targets("go:store.Store#Find", :calls)).to eq ["go:store.Base#Close"]
    expect(targets("go:App#run", :calls)).to eq ["go:store.Finder#Find"]
  end

  it "matches a type to the interfaces it satisfies" do
    expect(targets("go:store.Store", :inherits)).to include("go:store.Finder")
    expect(targets("go:store.Finder#Find", :implemented_by)).to eq ["go:store.Store#Find"]
  end
end
