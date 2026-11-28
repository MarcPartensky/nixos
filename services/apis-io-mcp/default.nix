# services/apis-io-mcp/default.nix
# apis.io catalog MCP server for hermes (Rust, crate in ../../mcp/apis-io-mcp-rs).
#
# Why a home-made server rather than the official one: apis.io publishes its
# MCP server only as a hosted Streamable HTTP endpoint (https://apis.io/mcp,
# 153 tools, 36 prompts, no source). The catalog itself is served by an open
# read-only REST API (https://apis.io/api/v1, keyless on the free tier), so a
# dozen typed tools plus a passthrough cover the same discovery surface with a
# fraction of the context, and the binary is a single static-ish Rust process
# (no npm, no python, no venv).
#
# The two gateway tools (apis_official_tools / apis_official_call) keep the
# official server reachable by name, so the paid-tier tools (ratings,
# cohorts, insights, VC portfolios) stay usable without loading 153 schemas.
#
# Free tier: no key needed. To use a paid key later, create a sops file and
# uncomment the block below (the binary reads APIS_IO_API_KEY_FILE, so the key
# never lands in the store nor in config.yaml); writes additionally require
# APIS_IO_ALLOW_WRITES=1 and confirm=true per call.
#
# Manual debug (keep stdin open, an EOF kills the request in flight):
#   { printf '{"jsonrpc":"2.0","id":1,"method":"tools/list"}\n'; sleep 5; } \
#     | apis-io-mcp-rs
{self, pkgs, config, ...}: let
  # Binary built as a flake output (mcp/default.nix): buildable without
  # evaluating this config (`nix build .#apis-io-mcp`).
  apis-io-mcp = self.packages.${pkgs.stdenv.hostPlatform.system}.apis-io-mcp;
in {
  environment.systemPackages = [apis-io-mcp];

  # services.sops.secrets."apis-io-mcp/api_key" = {
  #   key = "apis_io_api_key";
  #   sopsFile = ../../secrets/apis-io-mcp.yml;
  #   owner = "hermes";
  #   mode = "0400";
  # };

  services.hermes-agent.mcpServers.apis-io = {
    command = "${apis-io-mcp}/bin/apis-io-mcp-rs";
    args = [];
    env = {
      APIS_IO_BASE_URL = "https://apis.io/api/v1";
      # APIS_IO_API_KEY_FILE = config.sops.secrets."apis-io-mcp/api_key".path;
    };
    timeout = 120;
  };
}
