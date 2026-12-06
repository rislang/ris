require "./test_helper"

describe Iyi::TapeCallGraph::Contract do
  it "keeps field paths through encoding and joins" do
    paths = {0 => [["@buffer"]]}
    one = Iyi::TapeCallGraph::Contract.new([33], shrinks: paths,
      grows: {0 => [["@state"]]})
    read = Iyi::TapeCallGraph::Contract.decode(one.encode)
    read.shrinks.should eq(paths)
    read.grows.should eq({0 => [["@state"]]})
    other = Iyi::TapeCallGraph::Contract.new([1],
      shrinks: {0 => [["@other"]]})
    read.join(other).shrinks[0].should eq([["@buffer"], ["@other"]])
    read.join(other).grows[0].should eq([["@state"]])
  end

  it "keeps whole-parameter contracts byte-compatible" do
    paths = {1 => [[] of String]}
    contract = Iyi::TapeCallGraph::Contract.new([0, 1], shrinks: paths)
    contract.encode.should eq("3;0;0;0,1")
  end

  it "keeps a legacy whole-parameter effect conservative" do
    paths = {0 => [["@buffer"]]}
    precise = Iyi::TapeCallGraph::Contract.new([1], shrinks: paths)
    whole = Iyi::TapeCallGraph::Contract.decode("3;0;0;1")
    precise.join(whole).shrinks.should be_empty
    whole.join(precise).shrinks.should be_empty
    precise.join(whole).parameters.should eq([1])
  end

  it "rejects field effects for an absent parameter" do
    expect_raises(ArgumentError, "invalid tape field effects") do
      Iyi::TapeCallGraph::Contract.decode(
        %q(4;0;0;1;{"1":[["@buffer"]]};{}))
    end
  end

  it "keeps argument store paths through encoding and joins" do
    stores = [{1, ["@text"], 2, ["[]"]}]
    contract = Iyi::TapeCallGraph::Contract.new([0, 0, 0], stores: stores)
    read = Iyi::TapeCallGraph::Contract.decode(contract.encode)
    read.stores.should eq(stores)
    other = Iyi::TapeCallGraph::Contract.new([0, 0, 0],
      stores: [{2, [] of String, 1, ["@saved"]}])
    joined = Iyi::TapeCallGraph::Contract.decode(read.join(other).encode)
    joined.stores.should eq(stores + other.stores)
    read.join(read).stores.should eq(stores)
  end

  it "rejects stores involving an absent parameter" do
    expect_raises(ArgumentError, "invalid tape store effects") do
      Iyi::TapeCallGraph::Contract.decode(
        %q(5;0;0;0,0;{};{};[[1,[],2,[]]]))
    end
  end

  it "keeps result fields through encoding and joins" do
    one = Iyi::TapeCallGraph::Contract.new([4],
      results: {0 => [["@text"]]})
    read = Iyi::TapeCallGraph::Contract.decode(one.encode)
    read.results.should eq({0 => [["@text"]]})
    other = Iyi::TapeCallGraph::Contract.new([4],
      results: {0 => [["@other"]]})
    read.join(other).results[0].should eq([["@text"], ["@other"]])
    whole = Iyi::TapeCallGraph::Contract.decode("3;0;0;4")
    read.join(whole).results.should be_empty
  end
end
