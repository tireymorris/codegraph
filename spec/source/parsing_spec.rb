# frozen_string_literal: true

require "spec_helper"
require "support/source_tree"

RSpec.describe "Reading code a grammar trips over" do
  include SourceTree

  attr_reader :graph

  it "reads C split by preprocessor conditionals" do
    @graph = build_graph("a.c" => "#ifdef __cplusplus\nextern \"C\" {\n#endif\nint half(int n) { return n / 2; }\nint run(int n) {\n#if FAST\n  if (n > 1) {\n#else\n  if (n > 2) {\n#endif\n    return half(n);\n  }\n  return 0;\n}\n#ifdef __cplusplus\n}\n#endif\n")
    expect(targets("c:run", :calls)).to eq ["c:half"]
    expect(graph.node("c:run")[:locations]).to contain_exactly(include(line: 5, end_line: 14))
  end

  it "reads C++ classes full of macros" do
    @graph = build_graph("a.h" => "class CAPABILITY(\"mutex\") Lock {\n public:\n  SERIALIZE_METHODS\n  int one() REQUIRES_LOCK(mu) { return two(); }\n  int two() { return 2; }\n};\n", "a.cpp" => "#include \"a.h\"\n")
    expect(targets("cpp:Lock#one", :calls)).to eq ["cpp:Lock#two"]
  end

  it "reads Swift with conditional code and newer macros" do
    @graph = build_graph("A.swift" => "struct A {\n  func one() {\n    #if os(iOS)\n    B()\n      .two()\n    #endif\n    #expect(two() == 1)\n    if let x: Int = try? two() { }\n  }\n  func two() -> Int { 1 }\n}\n")
    expect(targets("swift:A#one", :calls)).to include "swift:A#two"
  end
end
