--[[--
A book library's lists: by author and by series, from one read of the
library (abs/client.lua's `parse_books`), so changing the view costs no
request.
]]

local Client = require("abs.client")

local Books = {}

--- Groups `books` by each name `names_of(book)` gives: a sorted list of
-- { name, books }.
function Books.group(books, names_of)
    local groups, by_name = {}, {}
    for _index, book in ipairs(books) do
        for _i, name in ipairs(names_of(book)) do
            local group = by_name[name]
            if not group then
                group = { name = name, books = {} }
                by_name[name] = group
                groups[#groups + 1] = group
            end
            group.books[#group.books + 1] = book
        end
    end
    table.sort(groups, function(a, b) return a.name:lower() < b.name:lower() end)
    return groups
end

--- A series' books in series order: by sequence, then title; books with no
-- sequence last.
function Books.series_order(books, series_name)
    local function sequence_of(book)
        for _i, series in ipairs(book.series or {}) do
            if series.name == series_name then return Client.sequence_number(series.sequence), series.sequence end
        end
        return nil
    end
    local sorted = {}
    for index, book in ipairs(books) do sorted[index] = book end
    table.sort(sorted, function(a, b)
        local a_number, b_number = sequence_of(a), sequence_of(b)
        if a_number ~= b_number then
            if not a_number then return false end
            if not b_number then return true end
            return a_number < b_number
        end
        return a.title:lower() < b.title:lower()
    end)
    return sorted, sequence_of
end

--- The authors of `books`: a sorted list of { name, books }.
function Books.by_author(books)
    return Books.group(books, function(book) return book.authors or {} end)
end

--- The series of `books`: a sorted list of { name, books }.
function Books.by_series(books)
    return Books.group(books, function(book)
        local names = {}
        for _i, entry in ipairs(book.series or {}) do names[#names + 1] = entry.name end
        return names
    end)
end

return Books
