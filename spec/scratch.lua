-- One scratch directory for the whole run, removed when the run ends, pass or
-- fail. The specs and the code under test put their files under TMPDIR, so
-- TMPDIR points into it for this process and everything it starts, and so does
-- os.tmpname, which ignores TMPDIR. Before this, every run left over a dozen
-- kopod-*spec-* directories behind, and /tmp is often RAM.
local Scratch = {}

local PREFIX = "kopod-run."

local function quote(text)
    return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function name_ok(dir, base)
    return type(dir) == "string"
        and dir:sub(1, #base + 1) == base .. "/"
        and dir:sub(#base + 2):match("^" .. PREFIX:gsub("%p", "%%%0") .. "%w+$") ~= nil
end

--- Makes the directory with mktemp under TMPDIR (or /tmp) and points TMPDIR
-- and os.tmpname at it. Raises when it cannot, rather than run unconfined.
function Scratch.start()
    local base = os.getenv("TMPDIR")
    if base == nil or base == "" then base = "/tmp" end
    base = base:gsub("/+$", "")  -- macOS's TMPDIR ends in a slash

    local pipe = assert(io.popen("mktemp -d " .. quote(base .. "/" .. PREFIX .. "XXXXXX")))
    local dir = pipe:read("*l")
    pipe:close()
    if not name_ok(dir, base) then
        error("could not make a scratch directory under " .. (base == "" and "/" or base))
    end

    local ffi = require("ffi")
    pcall(ffi.cdef, "int setenv(const char *, const char *, int);")
    if ffi.C.setenv("TMPDIR", dir, 1) ~= 0 then
        os.execute("rmdir " .. quote(dir))
        error("could not set TMPDIR")
    end

    local count = 0
    os.tmpname = function()
        count = count + 1
        local path = dir .. "/tmpname-" .. count
        assert(io.open(path, "w")):close()
        return path
    end

    Scratch.base, Scratch.dir = base, dir
    return dir
end

--- Removes the directory Scratch.start made, and nothing else: the path is
-- the one mktemp returned, checked again against the prefix.
function Scratch.finish()
    local dir = Scratch.dir
    Scratch.dir = nil
    if name_ok(dir, Scratch.base) then
        os.execute("rm -rf -- " .. quote(dir))
    end
end

return Scratch
