# C# tooling — project load support for Roslyn, treesitter syntax
# diagnostics, and an in-vim build.
#
# roslyn_ls (plugins/lsp.nix) needs a .NET SDK on PATH to load projects;
# the SDK below gives it one, for real semantic diagnostics when the
# project can be loaded from Linux. When it can't (Windows-targeted
# projects), ts_syntax keeps reporting parse errors so a broken buffer
# is never left without a signal.
#
# :Build / F9 runs `dotnet.exe msbuild -p:AppxPackage=false` (the
# Windows SDK, which builds the real project) from the nearest
# .sln/.slnx/.csproj above the open file and loads the result into the
# quickfix list — the existing F3/F4 (:cn/:cp) navigate the entries.
#
# The algorithmic bits (treesitter error walk, msbuild log parsing,
# build job) have no Nixvim DSL option, so they live as rawLua on the
# `vim.` table below rather than as loose lua files.
{ pkgs, ... }: {
  # Linux .NET 10 SDK (same version as the Windows dotnet the projects
  # build with) — lets roslyn_ls attempt to load projects. extraPackages
  # covers nvim wrapper setups; __csharp_dotnet_bin + the PATH line below
  # cover a plain nvim binary (this machine's case).
  extraPackages = [ pkgs.dotnetCorePackages.sdk_10_0 ];

  globals.__csharp_dotnet_bin = "${pkgs.dotnetCorePackages.sdk_10_0}/bin";

  userCommands.Build = {
    nargs = 0;
    desc = "dotnet msbuild -p:AppxPackage=false in the nearest .sln/.slnx/.csproj root";
    command = {
      __raw = "function() vim.csharp_build.run() end";
    };
  };

  keymaps = [
    {
      mode = "n";
      key = "<F9>";
      action = ":Build<CR>";
      options = {
        silent = true;
        noremap = true;
        desc = "Build project (dotnet msbuild)";
      };
    }
  ];

  autoCmd = [
    {
      event = [ "FileType" ];
      pattern = [ "cs" ];
      desc = "ts_syntax: treesitter syntax-error diagnostics for C#";
      callback = {
        __raw = "function(args) vim.ts_syntax.attach(args.buf) end";
      };
    }
  ];

  extraConfigLua = ''
    -- Put the Nix .NET SDK on PATH for this nvim process (and everything it
    -- spawns — LSP servers, :Build jobs) so roslyn_ls can shell out to
    -- `dotnet` and load projects.
    local dotnet_bin = vim.g.__csharp_dotnet_bin
    if dotnet_bin ~= "" and vim.fn.isdirectory(dotnet_bin) == 1 then
      vim.env.PATH = dotnet_bin .. ":" .. (vim.env.PATH or "")
    end

    -- ── C# tooling ─────────────────────────────────────────────────────────
    -- ts_syntax: treesitter parse-error diagnostics for C# buffers.
    -- Backs off while an LSP client already has diagnostics of its own on
    -- the buffer (Roslyn, once the project has loaded); if the client is
    -- attached but silent (e.g. it could not load a Windows-targeted
    -- project), the syntax errors still show.
    vim.ts_syntax = (function()
      local ns     = vim.api.nvim_create_namespace("ts_syntax")
      local uv     = vim.uv or vim.loop
      local timers = {}
      local M      = {}

      -- Topmost ERROR / missing nodes only: the children of an error node
      -- are reported by the parent, so prune subtrees without errors.
      local function collect(node, depth, out)
        if depth > 16 then return end
        local ty = node:type()
        if ty == "ERROR" or ty == "MISMATCHED_PARENS" or node:missing() then
          local srow, scol, erow, ecol = node:range()
          local msg = node:missing()
            and ("Missing " .. ty .. " (C# syntax)")
            or "Syntax error (C#)"
          table.insert(out, {
            lnum     = srow,
            col      = scol,
            end_lnum = erow,
            end_col  = ecol,
            severity = vim.diagnostic.severity.ERROR,
            message  = msg,
          })
          return
        end
        if not node:has_error() then return end
        local c = node:child()
        while c do
          collect(c, depth + 1, out)
          c = c:next_sibling()
        end
      end

      -- True when an attached LSP client has published diagnostics of its
      -- own on this buffer (i.e. is actually reporting, not just running).
      local function lsp_reporting(bufnr)
        if #vim.lsp.get_clients({ bufnr = bufnr }) == 0 then return false end
        for _, d in ipairs(vim.diagnostic.get(bufnr)) do
          if d.namespace ~= ns then return true end
        end
        return false
      end

      function M.refresh(bufnr)
        if not vim.api.nvim_buf_is_loaded(bufnr) then return end
        if vim.bo[bufnr].filetype ~= "cs" then return end
        if lsp_reporting(bufnr) then
          vim.diagnostic.reset(ns, bufnr)
          return
        end
        local parser = vim.treesitter.get_parser(bufnr)
        if not parser then
          vim.diagnostic.reset(ns, bufnr)
          return
        end
        local diags = {}
        for _, tree in pairs(parser:parse()) do
          collect(tree:root(), 0, diags)
        end
        vim.diagnostic.set(ns, bufnr, diags)
      end

      function M.attach(bufnr)
        M.refresh(bufnr)
        vim.api.nvim_create_autocmd(
          { "TextChanged", "TextChangedI", "InsertLeave", "BufEnter" },
          {
            buffer = bufnr,
            callback = function()
              local t = timers[bufnr]
              if t then t:close() end
              t = uv.new_timer()
              timers[bufnr] = t
              t:start(200, 0, vim.schedule_wrap(function()
                if timers[bufnr] == t then timers[bufnr] = nil end
                t:close()
                M.refresh(bufnr)
              end))
            end,
          }
        )
      end

      return M
    end)()

    -- csharp_build: run the project build and load msbuild output into the
    -- quickfix list (F3/F4 navigate).
    vim.csharp_build = (function()
      local M = {}

      -- C:\src\a\B.cs -> /mnt/c/src/a/B.cs (no-op for anything else)
      function M.windows_to_wsl(p)
        local drive, rest = p:match("^([A-Za-z]):[\\/](.*)$")
        if not drive then return p end
        rest = rest:gsub("\\", "/"):gsub("^/+", ""):gsub("/+$", "")
        if rest == "" then return "/mnt/" .. drive:lower() end
        return "/mnt/" .. drive:lower() .. "/" .. rest
      end

      -- "C:\x\Foo.cs(12,5): error CS1002: ; expected" -> quickfix item.
      -- Paths may contain spaces, so the file part is the shortest run up to
      -- the first (line,col); the severity word is captured and checked in
      -- Lua (patterns have no alternation).
      local line_re = "^%s*([^\n]-)%((%d+),(%d+)%)%: (%S+)%s+(.*)$"

      function M.parse(lines)
        local items = {}
        for _, line in ipairs(lines) do
          local file, lnum, col, sev, text = line:match(line_re)
          if file and (sev == "error" or sev == "warning") then
            table.insert(items, {
              filename = M.windows_to_wsl(file),
              lnum     = tonumber(lnum),
              col      = tonumber(col),
              type     = (sev == "error") and "E" or "W",
              text     = text,
            })
          end
        end
        return items
      end

      -- Nearest ancestor of `start` (inclusive) holding a .sln/.slnx/.csproj.
      local markers = { "*.sln", "*.slnx", "*.csproj" }

      function M.find_project_root(start)
        if vim.fn.isdirectory(start) ~= 1 then return nil end
        local dir = start
        while true do
          for _, marker in ipairs(markers) do
            if vim.fn.glob(dir .. "/" .. marker, 1) ~= "" then
              return dir
            end
          end
          local parent = dir:match("^(.*)/[^/]+$")
          if not parent then return nil end
          dir = parent
        end
      end

      local default_cmd = { "dotnet.exe", "msbuild", "-p:AppxPackage=false" }

      function M.run()
        local path = vim.fn.expand("%:p:h")
        if path == "" or path == "." then
          vim.notify("csharp_build: open a file inside the project first",
            vim.log.levels.WARN)
          return
        end
        local root = M.find_project_root(path)
        if not root then
          vim.notify("csharp_build: no .sln/.slnx/.csproj above " .. path,
            vim.log.levels.WARN)
          return
        end
        -- Override with vim.g.csharp_build_cmd = { ... } if the build
        -- command ever changes.
        local cmd = vim.deepcopy(vim.g.csharp_build_cmd or default_cmd)
        local exe = vim.fn.exepath(cmd[1])
        if exe == "" then
          vim.notify("csharp_build: " .. cmd[1] .. " not found on PATH",
            vim.log.levels.ERROR)
          return
        end
        cmd[1] = exe
        vim.notify("Building " .. root .. " (" .. table.concat(cmd, " ") .. ")",
          vim.log.levels.INFO)
        local log = {}
        -- Returns the job id (nil when no build was started).
        local jid = vim.fn.jobstart(cmd, {
          cwd       = root,
          on_stdout = function(_, data) vim.list_extend(log, data) end,
          on_stderr = function(_, data) vim.list_extend(log, data) end,
          on_exit   = function(_, code)
            local items = M.parse(log)
            vim.fn.setqflist(items, "r")
            if #items > 0 then
              vim.cmd("botright copen")
              vim.notify(
                ("csharp_build: %d problem(s), F3/F4 to navigate"):format(#items),
                vim.log.levels.WARN)
            elseif code == 0 then
              vim.notify("csharp_build: build succeeded", vim.log.levels.INFO)
            else
              vim.notify(
                ("csharp_build: failed (exit %d). Log tail:\n%s"):format(
                  code, table.concat(log, "\n"):sub(-1200)),
                vim.log.levels.ERROR)
            end
          end,
        })
        return jid
      end

      return M
    end)()
  '';
}
