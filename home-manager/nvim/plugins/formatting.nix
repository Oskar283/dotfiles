# conform.nvim — format-on-save.
# Formatter binaries are provided as Nix packages in extraPackages so they
# are available on the Neovim wrapper's PATH without polluting the global env.
#
# stylua reads ~/.stylua.toml which is placed there by home-manager/stylua.nix.
#
# Files that must never be formatted (generated sources, build output) are
# filtered out by lua/formatting.lua, shared between format-on-save and the
# manual <leader>f keymap. VS Code project files (.vscode/*.json) are JSONC
# rather than strict json, so they are detected as such and formatted with
# prettier instead of being skipped.
{ pkgs, ... }:
{
  # Loaded into the nvim config dir (on the runtimepath) so the code can
  # require("formatting"). Relative to this file, which lives in plugins/.
  extraFiles = {
    "lua/formatting.lua".source = ../lua/formatting.lua;
  };

  # .json files under a .vscode/ directory are JSONC (they may contain
  # comments). Lua pattern; vim.filetype.add anchors it with ^...$ and
  # checks patterns before the .json extension rule.
  filetype.pattern = {
    ".*/%.vscode/[^/]*%.json" = "jsonc";
  };

  plugins.conform-nvim = {
    enable = true;

    settings = {
      formatters.stylua.args = {
        __raw = ''{ "--config-path", vim.fn.expand("~/.stylua.toml"), "-" }'';
      };

      formatters_by_ft = {
        bzl = [ "buildifier" ];
        cpp = [ "clang_format" ];
        javascript = [ "prettier" ];
        json = [ "prettier" ];
        jsonc = [ "prettier" ];
        lua = [ "stylua" ];
        markdown = [ "prettier" ];
        nix = [ "nixfmt" ];
        python = [ "black" ];
        rust = [ "rustfmt" ];
      };

      format_on_save = {
        __raw = ''
          function(bufnr)
            if require("formatting").ignored(bufnr) then return nil end
            return { timeout_ms = 500, lsp_format = "fallback" }
          end
        '';
      };
    };
  };

  # Manual format (normal and visual mode) — skips the same files.
  keymaps = [
    {
      mode = [ "n" "v" ];
      key = "<leader>f";
      action = {
        __raw = ''
          function()
            if require("formatting").ignored(0) then return end
            require("conform").format({ lsp_format = "fallback" })
          end
        '';
      };
      options.desc = "Format buffer with conform";
    }
  ];

  # Formatter binaries available to the Neovim wrapper
  extraPackages = with pkgs; [
    black
    prettier
    clang-tools # provides clang-format
    stylua
    buildifier
    nixfmt
  ];
}
