local sha256 = require("feed.sha256")

-- Digests from coreutils' sha256sum.
describe("sha256", function()
    local vectors = {
        { "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" },
        { "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
        { "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1" },
        -- Either side of the padding boundary, and a whole block.
        { string.rep("a", 55), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318" },
        { string.rep("a", 56), "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a" },
        { string.rep("a", 64), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb" },
        { string.rep("x", 1000), "44f8354494a5ba03ba1792a8d3e9c534c47a9181980fde7a3f44b06ef2ae7c7f" },
        { "caf\195\169 \240\159\152\128", "043764df773ac7ceea6175e1498893e6ee33e79885288417cc1d75cba6094827" },
    }
    for index, vector in ipairs(vectors) do
        it("matches sha256sum on vector " .. index, function()
            assert_.equal(vector[2], sha256(vector[1]))
        end)
    end
end)
