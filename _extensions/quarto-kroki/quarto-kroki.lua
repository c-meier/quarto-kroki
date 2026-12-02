local crossref = ""
local fig = 1

-- File extensions that map directly to Kroki diagram types.
-- Images referencing these files (e.g. ![](diagram.excalidraw)) are rendered
-- to inline SVG at build time, matching the old markdown-slides behaviour.
local DIAGRAM_FILE_EXTS = {
    excalidraw = "excalidraw",
    pikchr     = "pikchr",
    mermaid    = "mermaid",
    plantuml   = "plantuml",
    graphviz   = "graphviz",
    dot        = "graphviz",
    svgbob     = "svgbob",
}

local function get_kroki_url()
    local url = "https://kroki.io"
    local meta = quarto.metadata.get("kroki.serviceUrl")
    if meta then
        local s = pandoc.utils.stringify(meta):match("^%s*(.-)%s*$")
        if s ~= "" then url = s:gsub("/$", "") end
    end
    return url
end

-- The body is sent as text/plain: curl's default (x-www-form-urlencoded) is
-- rejected with HTTP 400 by recent Kroki servers once the body exceeds 1024
-- bytes. -L follows redirects (e.g. http -> https) instead of returning an
-- empty body. The source is piped via stdin to avoid argv size limits.
local function kroki_svg(diagram_kind, content)
    return pandoc.pipe("curl", {
        "-sS", "-L",
        "-H", "Content-Type: text/plain",
        "--data-binary", "@-",
        get_kroki_url() .. "/" .. diagram_kind .. "/svg",
    }, content)
end

-- Replace remote font URLs in SVG <style> blocks with base64 data URIs so that
-- the presentation does not require cross-origin font fetches (CORS-blocked).
-- Bundled fonts (in fonts/ next to this script) are preferred over network downloads.
local _script_dir = pandoc.path.directory(PANDOC_SCRIPT_FILE)
local _bundled_fonts = {
    -- excalidraw.com restricts FG_Virgil downloads; use bundled copy
    ["https://excalidraw.com/FG_Virgil.woff2"] = pandoc.path.join({_script_dir, "fonts", "FG_Virgil.woff2"}),
    ["https://excalidraw.com/Cascadia.woff2"]  = pandoc.path.join({_script_dir, "fonts", "Cascadia.woff2"}),
}
local _font_cache = {}
local function inline_fonts(svg)
    return svg:gsub('url%("(https?://[^"]+%.woff[^"]*)"%)', function(url)
        if _font_cache[url] == nil then
            local bytes
            local local_path = _bundled_fonts[url]
            if local_path then
                local f = io.open(local_path, "rb")
                if f then bytes = f:read("*a"); f:close() end
            end
            if not bytes or #bytes == 0 then
                bytes = pandoc.pipe("curl", {"-s", "-f", url}, "")
            end
            -- Only embed if the data looks like a font (wOFF/wOF2/TTF/OTF magic bytes)
            if bytes and #bytes > 4 then
                local sig = bytes:sub(1, 4)
                if sig == "wOFF" or sig == "wOF2" or sig == "OTTO" or sig:byte(1) == 0 then
                    local b64 = pandoc.pipe("base64", {"-w", "0"}, bytes):gsub("%s+", "")
                    _font_cache[url] = 'url("data:font/woff2;base64,' .. b64 .. '")'
                else
                    _font_cache[url] = false  -- not a font; keep original URL
                end
            else
                _font_cache[url] = false
            end
        end
        return _font_cache[url] or 'url("' .. url .. '")'
    end)
end

function Image(el)
    local ext = el.src:match("%.([^%.]+)$")
    if not ext then return nil end
    local diagram_kind = DIAGRAM_FILE_EXTS[ext:lower()]
    if not diagram_kind then return nil end

    local f = io.open(el.src, "r")
    if not f then
        quarto.log.warning("quarto-kroki: cannot open " .. el.src)
        return nil
    end
    local content = f:read("*a")
    f:close()

    local svg_data = inline_fonts(kroki_svg(diagram_kind, content))
    if not svg_data or svg_data == "" then
        quarto.log.warning("quarto-kroki: Kroki returned empty SVG for " .. el.src)
        return nil
    end
    if not svg_data:find("<svg", 1, true) then
        quarto.log.warning("quarto-kroki: Kroki returned an error for " .. el.src
            .. ": " .. svg_data:sub(1, 200))
        return nil
    end

    -- Wrap in a div, applying width from image attributes if present.
    -- height=0% is a sentinel meaning "let SVG determine its height" — ignored.
    local w = el.attributes["width"]
    local style = w and (' style="width:' .. w .. ';max-width:100%"') or ""
    local html = '<div class="kroki-svg"' .. style .. '>' .. svg_data .. '</div>'

    if FORMAT:match "latex" or FORMAT:match "beamer" then
        return InsertSvgLatex(svg_data)
    else
        return pandoc.RawInline("html", html)
    end
end

function CodeBlock(el)
    -- Capture the name of the cross reference (identifier) if exist
    crossref = el.identifier or ""
    -- Some times the label could be in attributes (name=...)
    if crossref == "" and el.attributes and el.attributes["name"] then
        crossref = el.attributes["name"]
    end
    -- Normalize: remove common prefixes like "fig:"
    if crossref ~= "" then
        crossref = string.gsub(crossref, "^fig:", "")
    end
    -- Detect the languaje
    local language = ""
    if el.classes and #el.classes > 0 then
        language = el.classes[1]
    elseif el.attributes and el.attributes["language"] then
        language = el.attributes["language"]
    else
        language = "plaintext"
    end
    -- Strip curly braces if present
    language = string.gsub(language, "^%{(.+)%}$", "%1")

    -- Only process blocks that start with kroki-
    if not string.match(language, "^kroki%-") then
        return el
    end

    local text = el.text
    local diagram_kind = string.sub(language, 7)

    local svg_data = inline_fonts(kroki_svg(diagram_kind, text))

    -- print("---FORMAT---: ", FORMAT)
    if FORMAT:match 'latex' or FORMAT:match 'beamer' then
        return InsertSvgLatex(svg_data)
    end
    local sized = size_svg(svg_data, el.attributes["width"], el.attributes["height"])
    if sized then
        return pandoc.RawBlock("html", sized)
    end
    return pandoc.Para({ pandoc.RawInline("html", svg_data) })
end

-- Honour width/height attributes on a kroki code block, e.g.
--   ```{.kroki-pikchr width=100% height=2.6em}
-- The SVG fills a box of that size, keeping its aspect ratio (viewBox).
-- height=0% is a sentinel meaning "let SVG determine its height".
-- Returns nil when no size is requested.
function size_svg(svg, w, h)
    if w == "" then w = nil end
    if h == "" or h == "0" or h == "0%" then h = nil end
    if not w and not h then return nil end

    local svg_css = h and "width:100%;height:100%" or "width:100%;height:auto"
    svg = svg:gsub("<svg(%s[^>]*)>", function(attrs)
        -- pikchr quotes attributes with ', most other engines with "
        local q = attrs:match("%sstyle=([\"'])")
        if q then
            attrs = attrs:gsub("%sstyle=" .. q, function(s) return s .. svg_css .. ";" end, 1)
        else
            attrs = attrs .. ' style="' .. svg_css .. '"'
        end
        return "<svg" .. attrs .. ">"
    end, 1)

    local div_css = (w and ("width:" .. w .. ";max-width:100%;") or "")
        .. (h and ("height:" .. h .. ";") or "")
    return '<div class="kroki-svg" style="' .. div_css .. '">' .. svg .. '</div>'
end

function InsertSvgLatex(svg_data)
    if not os.exists("assets/") then
        os.mkdir("assets/")
    end

    local file_name
    if crossref == "" then
        file_name = "assets/fig-" .. tostring(fig)
    else
        file_name = "assets/" .. crossref
    end

    local file = io.open(file_name .. ".svg", 'w')
    file:write(svg_data)
    file:close()

    if os.executable_exists("inkscape") then
        pandoc.pipe("inkscape", { "--export-type=pdf", file_name .. ".svg" }, "")
        fig = fig + 1
        return pandoc.Para({ pandoc.Image({}, file_name .. ".pdf") })
    else
        print("\nError: Inkscape has to be installed and added to PATH.\n")
        return pandoc.Para({ pandoc.Str("Error: Inkscape has to be installed and added to PATH.") })
    end
end

os.platform = function()
    local sep = package.config:sub(1, 1)
    if sep == '\\' then
        return "Windows"
    elseif sep == '/' then
        return "Unix/Linux"
    else
        return "Unknown OS"
    end
end


-- Function taken from: github.com/mokeyish/obsidian-enhancing-export/lua/polyfill.lua
-- https://github.com/mokeyish/obsidian-enhancing-export/blob/16cdb17ef673e822e03e6d270aa33b28079774cc/lua/polyfill.lua
os.mkdir = function(dir)
    if os.exists(dir) then
        return
    end
    if os.platform == "Windows" then
        dir = os.text.toencoding(dir)
        os.execute('mkdir "' .. dir .. '"')
    else
        os.execute('mkdir -p "' .. dir .. '"')
    end
end


-- Function modified from: github.com/mokeyish/obsidian-enhancing-export/lua/polyfill.lua
-- https://github.com/mokeyish/obsidian-enhancing-export/blob/16cdb17ef673e822e03e6d270aa33b28079774cc/lua/polyfill.lua
os.exists = function(path)
    local command
    if os.platform == "Windows" then
        path = string.gsub(path, "/", "\\")
        path = os.text.toencoding(path)
        command = 'if exist "' .. path .. '" (exit 0) else (exit 1)' -- For Windows
    else
        command = 'test -e "' .. path .. '"'                         -- For Unix/Linux
    end

    local _, _, code = os.execute(command)
    return code == 0
end


os.executable_exists = function(name)
    local command
    if os.platform == "Windows" then
        command = "where " .. name .. " >nul 2>nul"       -- For Windows
    else
        command = "which " .. name .. " > /dev/null 2>&1" -- For Unix/Linux
    end

    local _, _, code = os.execute(command)
    return code == 0
end
