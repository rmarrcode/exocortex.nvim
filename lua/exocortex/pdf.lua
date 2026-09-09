local M = {}

local DEFAULT_MAX_BYTES = 25 * 1024 * 1024
local DEFAULT_MAX_CHARS = 750000
local INDEX_NAME = "EXOCORTEX_PDF_INDEX.txt"

local PY_SCRIPT = [[
import sys

path = sys.argv[1]

reader = None
errors = []

try:
    from pypdf import PdfReader
    reader = PdfReader(path)
except Exception as exc:
    errors.append("pypdf: " + str(exc))

if reader is None:
    try:
        from PyPDF2 import PdfReader
        reader = PdfReader(path)
    except Exception as exc:
        errors.append("PyPDF2: " + str(exc))

if reader is None:
    sys.stderr.write("; ".join(errors) or "no Python PDF reader available")
    sys.exit(2)

for page_number, page in enumerate(reader.pages, 1):
    text = page.extract_text() or ""
    print("\n\n--- page %d ---\n" % page_number)
    print(text)
]]

local function basename(path)
  return path:match("([^/]+)$") or path
end

local function dirname(path)
  return path:match("^(.+)/[^/]+$") or ""
end

local function trim_output(text, max_chars)
  text = (text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  if max_chars and max_chars > 0 and #text > max_chars then
    text = text:sub(1, max_chars) .. "\n\n[... PDF text truncated by Exocortex ...]\n"
  end
  return text
end

local function command_candidates(path)
  local candidates = {}

  if vim.fn.executable("pdftotext") == 1 then
    table.insert(candidates, {
      name = "pdftotext",
      args = { "pdftotext", "-layout", path, "-" },
    })
  end

  if vim.fn.executable("mutool") == 1 then
    table.insert(candidates, {
      name = "mutool",
      args = { "mutool", "draw", "-F", "txt", "-o", "-", path },
    })
  end

  if vim.fn.executable("python3") == 1 then
    table.insert(candidates, {
      name = "python3+pypdf",
      args = { "python3", "-c", PY_SCRIPT, path },
    })
  end

  if vim.fn.executable("uvx") == 1 then
    table.insert(candidates, {
      name = "uvx+pypdf",
      args = { "uvx", "--from", "pypdf", "python", "-c", PY_SCRIPT, path },
    })
  end

  if vim.fn.executable("strings") == 1 then
    table.insert(candidates, {
      name = "strings fallback",
      args = { "strings", "-n", "6", path },
    })
  end

  return candidates
end

function M.sidecar_path(path)
  return path .. ".txt"
end

function M.index_path(root)
  return root .. "/" .. INDEX_NAME
end

function M.extract_sync(path, opts)
  opts = opts or {}

  local stat = (vim.uv or vim.loop).fs_stat(path)
  local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
  if not stat or stat.type ~= "file" then
    return nil, nil, "not a readable file"
  end
  if max_bytes > 0 and stat.size > max_bytes then
    return nil, nil, string.format("PDF is too large: %d bytes", stat.size)
  end

  local errors = {}
  local candidates = command_candidates(path)
  if #candidates == 0 then
    return nil, nil, "no PDF text extractor found; install poppler-utils, mupdf-tools, or uv"
  end

  for _, candidate in ipairs(candidates) do
    local result = vim.system(candidate.args, { text = true }):wait()
    if result.code == 0 then
      return trim_output(result.stdout or "", opts.max_chars or DEFAULT_MAX_CHARS), candidate.name
    end
    local detail = vim.trim(result.stderr ~= "" and result.stderr or (result.stdout or "failed"))
    table.insert(errors, candidate.name .. ": " .. detail)
  end

  return nil, nil, table.concat(errors, "; ")
end

function M.extract_async(path, opts, on_done)
  opts = opts or {}
  on_done = on_done or function() end

  local stat = (vim.uv or vim.loop).fs_stat(path)
  local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
  if not stat or stat.type ~= "file" then
    on_done(nil, nil, "not a readable file")
    return
  end
  if max_bytes > 0 and stat.size > max_bytes then
    on_done(nil, nil, string.format("PDF is too large: %d bytes", stat.size))
    return
  end

  local candidates = command_candidates(path)
  if #candidates == 0 then
    on_done(nil, nil, "no PDF text extractor found; install poppler-utils, mupdf-tools, or uv")
    return
  end

  local errors = {}
  local function attempt(index)
    local candidate = candidates[index]
    if not candidate then
      on_done(nil, nil, table.concat(errors, "; "))
      return
    end

    vim.system(candidate.args, { text = true }, function(result)
      vim.schedule(function()
        if result.code == 0 then
          on_done(trim_output(result.stdout or "", opts.max_chars or DEFAULT_MAX_CHARS), candidate.name)
          return
        end

        local detail = vim.trim(result.stderr ~= "" and result.stderr or (result.stdout or "failed"))
        table.insert(errors, candidate.name .. ": " .. detail)
        attempt(index + 1)
      end)
    end)
  end

  attempt(1)
end

local function write_lines(path, lines)
  local dir = dirname(path)
  if dir ~= "" then
    vim.fn.mkdir(dir, "p")
  end

  local file, err = io.open(path, "w")
  if not file then
    return nil, err
  end

  file:write(table.concat(lines, "\n"))
  file:write("\n")
  file:close()
  return true
end

function M.extract_to_sidecar_async(path, opts, on_done)
  opts = opts or {}
  on_done = on_done or function() end

  M.extract_async(path, opts, function(text, extractor, err)
    if not text then
      on_done(nil, err)
      return
    end

    local sidecar = M.sidecar_path(path)
    local ok, write_err = write_lines(sidecar, {
      "# " .. basename(path),
      "",
      "Extracted from PDF by Exocortex using " .. (extractor or "unknown extractor") .. ".",
      "",
      text,
    })
    if not ok then
      on_done(nil, write_err)
      return
    end

    on_done(sidecar, nil, extractor)
  end)
end

local function relative_to(root, path)
  if path:sub(1, #root + 1) == root .. "/" then
    return path:sub(#root + 2)
  end
  return path
end

local function write_index(root, result)
  if (#result.sidecars == 0 and #result.errors == 0) then
    return
  end

  local lines = {
    "PDF text extraction summary.",
    "",
    "Generated sidecars:",
  }

  if #result.sidecars == 0 then
    table.insert(lines, "- none")
  else
    for _, sidecar in ipairs(result.sidecars) do
      table.insert(lines, "- " .. relative_to(root, sidecar))
    end
  end

  if #result.errors > 0 then
    table.insert(lines, "")
    table.insert(lines, "Failed PDFs:")
    for _, item in ipairs(result.errors) do
      table.insert(lines, "- " .. item.path .. ": " .. item.error)
    end
  end

  local path = M.index_path(root)
  local ok = write_lines(path, lines)
  if ok then
    table.insert(result.generated_files, path)
  end
end

function M.extract_tree_async(root, opts, on_done)
  opts = opts or {}
  on_done = on_done or function() end

  vim.system({ "find", ".", "-type", "f", "-iname", "*.pdf", "-not", "-path", "./.git/*" }, {
    text = true,
    cwd = root,
  }, function(find_result)
    vim.schedule(function()
      if find_result.code ~= 0 then
        on_done(nil, vim.trim(find_result.stderr ~= "" and find_result.stderr or "find failed"))
        return
      end

      local pdfs = {}
      for line in (find_result.stdout or ""):gmatch("[^\n]+") do
        local rel = line:gsub("^%./", "")
        if rel ~= "" then
          table.insert(pdfs, rel)
        end
      end
      table.sort(pdfs)

      local result = {
        pdfs = #pdfs,
        sidecars = {},
        errors = {},
        generated_files = {},
      }

      local function next_pdf(index)
        if index > #pdfs then
          write_index(root, result)
          on_done(result)
          return
        end

        local rel = pdfs[index]
        M.extract_to_sidecar_async(root .. "/" .. rel, opts, function(sidecar, err)
          if sidecar then
            table.insert(result.sidecars, sidecar)
            table.insert(result.generated_files, sidecar)
          else
            table.insert(result.errors, { path = rel, error = err or "unknown extraction error" })
          end
          next_pdf(index + 1)
        end)
      end

      next_pdf(1)
    end)
  end)
end

function M.cleanup(files)
  for _, path in ipairs(files or {}) do
    if path and path ~= "" then
      pcall(os.remove, path)
    end
  end
end

function M.read_into_buffer(buf, path, opts)
  local text, extractor, err = M.extract_sync(path, opts or {})
  local lines

  if text then
    lines = {
      "# " .. basename(path),
      "",
      "Extracted from PDF by Exocortex using " .. (extractor or "unknown extractor") .. ".",
      "",
    }
    vim.list_extend(lines, vim.split(text, "\n", { plain = true }))
  else
    lines = {
      "# " .. basename(path),
      "",
      "Could not extract text from this PDF.",
      "",
      err or "unknown extraction error",
    }
  end

  vim.bo[buf].modifiable = true
  vim.bo[buf].readonly = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].buftype = ""
  vim.bo[buf].swapfile = false
  vim.bo[buf].modified = false
  vim.bo[buf].readonly = true
  vim.bo[buf].modifiable = false
end

return M
