-- Seam syntax highlighting for .sm and .smi files.
-- The token rules follow compiler/lexer/lexer.odin.

local t = thor.theme

local function set(words)
    local s = {}
    for _, w in ipairs(words) do
        s[w] = true
    end
    return s
end

local KEYWORDS = set {
    "if", "else", "then", "ifx", "for", "return", "defer", "errdefer",
    "or_return", "or_else", "or_break", "case", "break", "continue", "struct",
    "union", "enum", "enum_flags", "using", "cast", "xx", "push_context",
    "operator",
}

local CONSTANTS = set { "true", "false", "null", "it", "it_index", "context" }

local TYPES = set {
    "s8", "s16", "s32", "s64", "u8", "u16", "u32", "u64", "int", "float",
    "f32", "f64", "bool", "string", "void", "Type", "Any", "Code", "Typed_Code",
    "Type_Info_Tag", "Type_Info", "Type_Info_Integer", "Type_Info_Pointer",
    "Type_Info_Enum", "Type_Info_Struct", "Type_Info_Array", "Type_Info_Distinct",
}

local TYPE_KEYWORDS = set { "struct", "union", "enum", "enum_flags" }

local IDENT = "^[%a_\128-\255][%w_\128-\255]*"

local function lex(src)
    local _
    local spans = {}
    local n = #src
    local p = 1

    -- s and e are 1-based and inclusive; spans are 0-based with an exclusive end.
    local function push(s, e, role)
        if e >= s then
            spans[#spans + 1] = { s - 1, e, role }
        end
    end

    -- The first non-blank position at or after i.
    local function skip_blank(i)
        local _, e = src:find("^[ \t\r\n]*", i)
        return e + 1
    end

    while p <= n do
        local c = src:sub(p, p)
        local s, e, name

        if c:find("[ \t\r\n]") then
            _, e = src:find("^[ \t\r\n]+", p)
            p = e + 1

        elseif src:find("^//", p) then
            e = src:find("\n", p, true) or (n + 1)
            local stop = e - 1
            if src:sub(stop, stop) == "\r" then stop = stop - 1 end
            push(p, stop, t.comments)
            p = e

        elseif src:find("^/%*", p) then
            -- Block comments nest.
            local depth, i = 0, p
            while i <= n do
                if src:find("^/%*", i) then
                    depth = depth + 1
                    i = i + 2
                elseif src:find("^%*/", i) then
                    depth = depth - 1
                    i = i + 2
                    if depth == 0 then break end
                else
                    i = i + 1
                end
            end
            push(p, i - 1, t.comments)
            p = i

        elseif c == '"' then
            local i = p + 1
            while i <= n do
                local ch = src:sub(i, i)
                if ch == "\\" then
                    i = i + 2
                elseif ch == '"' or ch == "\n" then
                    break
                else
                    i = i + 1
                end
            end
            e = math.min(i, n)
            push(p, e, t.strings)
            p = e + 1

        elseif c == "#" then
            s, e, name = src:find("^#([%a_][%w_]*)", p)
            if not s then
                p = p + 1
            elseif name == "string" then
                -- #string DELIM, body, then DELIM as the first text of a line.
                local ds, de, delim = src:find("^[ \t]*([%a_][%w_]*)", e + 1)
                if not ds then
                    push(p, e, t.attributes)
                    p = e + 1
                else
                    push(p, de, t.attributes)
                    local body = (src:find("\n", de + 1, true) or n) + 1
                    local i, stop, stop_e = body, nil, nil
                    while i <= n do
                        local ls, le = src:find("^[ \t]*" .. delim, i)
                        if ls and not src:find("^[%w_]", le + 1) then
                            stop, stop_e = le - #delim + 1, le
                            break
                        end
                        i = (src:find("\n", i, true) or n) + 1
                    end
                    if stop then
                        push(body, stop - 1, t.strings)
                        push(stop, stop_e, t.attributes)
                        p = stop_e + 1
                    else
                        push(body, n, t.strings)
                        p = n + 1
                    end
                end
            elseif name == "type" then
                local _, fe = src:find("^,[ \t]*distinct", e + 1)
                if fe and not src:find("^[%w_]", fe + 1) then
                    e = fe
                end
                push(p, e, t.attributes)
                p = e + 1
            else
                push(p, e, t.attributes)
                p = e + 1
            end

        elseif c == "@" then
            s, e = src:find("^@[%a_][%w_]*", p)
            e = e or p
            push(p, e, t.tags)
            p = e + 1

        elseif c:find("%d") then
            s, e = src:find("^0[xX][%x_]+", p)
            if not s then s, e = src:find("^0[bB][01_]+", p) end
            if not s then s, e = src:find("^0[oO][0-7_]+", p) end
            if not s then
                -- A '.' needs a digit after it, so "0..<n" stays a range.
                s, e = src:find("^%d[%d_]*", p)
                local fs, fe = src:find("^%.%d[%d_]*", e + 1)
                if fs then e = fe end
                local xs, xe = src:find("^[eE][+-]?%d+", e + 1)
                if xs then e = xe end
            end
            push(p, e, t.numbers)
            p = e + 1

        elseif c == "$" then
            s, e = src:find(IDENT, p + 1)
            e = e or p
            push(p, e, t.parameters)
            p = e + 1

        elseif src:find(IDENT, p) then
            s, e = src:find(IDENT, p)
            local word = src:sub(s, e)
            if KEYWORDS[word] then
                push(s, e, t.keywords)
            elseif CONSTANTS[word] then
                push(s, e, t.conflict)
            elseif TYPES[word] then
                push(s, e, t.warning)
            else
                -- Name :: (...) declares a procedure, Name :: struct/#type a type,
                -- name(...) calls a procedure.
                local after = skip_blank(e + 1)
                if src:find("^::", after) then
                    local v = skip_blank(after + 2)
                    local _, ve, kw = src:find("^([%a_][%w_]*)", v)
                    if src:find("^%(", v) then
                        push(s, e, t.functions)
                    elseif (kw and TYPE_KEYWORDS[kw]) or (src:sub(v, v + 4) == "#type" and not src:find("^[%w_]", v + 5)) then
                        push(s, e, t.warning)
                    end
                elseif src:find("^%(", e + 1) then
                    push(s, e, t.functions)
                end
            end
            p = e + 1

        elseif c:find("[%+%-%*/%%&|%^~!<>=:%.`]") then
            _, e = src:find("^[%+%-%*/%%&|%^~!<>=:%.`]+", p)
            push(p, e, t.operators)
            p = e + 1

        else
            p = p + 1
        end
    end
    return spans
end

thor.register_language {
    name       = "Seam",
    extensions = { ".sm", ".smi" },
    highlight  = lex,
}
