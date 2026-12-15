local Fuzz = require("fuzz")

-- A short, fixed slice of the fuzz harness, so a regression in what it checks
-- fails the ordinary test run. `just fuzz` runs it properly.
describe("fuzz harness (fixed slice)", function()
    for _, target in ipairs(Fuzz.TARGET_ORDER) do
        it(target .. " holds its properties for 300 cases", function()
            local failures = Fuzz.run(300, 1, target)
            if #failures > 0 then
                local failure = failures[1]
                error(string.format("%s seed=%d case=%d: %s\n      replay: luajit tools/fuzz.lua replay %s %d %d",
                    failure.target, failure.seed, failure.index, failure.err,
                    failure.target, failure.seed, failure.index), 0)
            end
        end)
    end
end)
