-- Shared formatting policy for conform.nvim (see plugins/formatting.nix):
-- which files must never be formatted, on save or manually.
--
-- Loaded into the Neovim runtime via extraFiles, so the format_on_save hook
-- and the <leader>f manual-format keymap share one definition of the
-- ignore list.
local M = {}

-- Lua patterns (not globs, not regex — escape "." as "%.") matched against
-- the buffer's full file name.
M.ignore_patterns = {
  "%.resx$", -- generated .NET resource files
  "/%.vs/",  -- Visual Studio project metadata
  "/obj/",   -- build output
  "/bin/",   -- build output
}

--- True when the file at `name` must never be formatted.
function M.ignored_path(name)
  for _, p in ipairs(M.ignore_patterns) do
    if name:match(p) then
      return true
    end
  end
  return false
end

--- True when buffer `bufnr` holds a file that must never be formatted.
function M.ignored(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return false
  end
  return M.ignored_path(name)
end

return M
