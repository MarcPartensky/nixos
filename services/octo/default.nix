# services/octo/default.nix
# Octo (github.com/winters27/octo, GPL-3, Rust): OpenSubsonic proxy in front of
# Navidrome. It adds what Navidrome cannot do:
#   - search outside the library (Deezer + YouTube Music + Last.fm) and play a
#     missing track right away, as a YouTube preview via yt-dlp;
#   - recommendations AS PLAYLISTS: radio that learns from listens, charts,
#     genre/decade/year mixes drawn from the library, and Made-for-you lists;
#   - above all: download on a heart (or a "+") the missing track, tag it and
#     drop it into the library that Navidrome scans.
#
# IMPORTANT: an app pointed at Navidrome (tower:4533) gets NONE of this. Octo's
# playlists and stations only exist on Octo's own Subsonic API, port 5274. That
# is why the port is published on every interface (like Navidrome's 4533) and
# not on 127.0.0.1 only: the tailnet clients (Supersonic on the Mac, aonsoku)
# must be able to point at http://tower:5274.
#
# Three OCI containers (podman, virtualisation.oci-containers, same scheme as
# services/aonsoku):
#   - octo          : the app + its Subsonic API on 5274 (octo.marcpartensky.com),
#                     on the host network so it reaches Navidrome on
#                     127.0.0.1:4533;
#   - octo-yt-dlp-shim : yt-dlp + deno behind /search and /stream, published on
#                     127.0.0.1:5275 only, called by octo on loopback;
#   - octo-sonic    : reads each song once (1 CPU, 1 song at a time) for the
#                     "Sounds alike" radio and the transition profiles,
#                     published on 127.0.0.1:5276 only.
#
# Settings: every documented knob is set explicitly here instead of relying on
# an image default that changes between releases. The names are Octo's
# appsettings sections (Section__Key), i.e. what docker-compose.yml maps the
# UPPER_SNAKE keys of .env.example to.
{
  config,
  lib,
  pkgs,
  ...
}: let
  dataDir = "/var/lib/octo";
  # Shared library (`media` group, setgid): downloaded files keep the media
  # group and stay readable by navidrome/jellyfin.
  musicDir = "/srv/media/music";
  # One tag for the three containers: upstream ships them together and the
  # proxy/shim/sonic protocols must stay aligned.
  tag = "2026.12.05";
in {
  # ── Containers (k3s, were rootful podman) ────────────────────────────────
  # Three pods. octo keeps the host network because it reaches Navidrome on
  # 127.0.0.1:4533 and the shim/sonic on loopback ports; the shim and sonic bind
  # 8080 inside their image, so they are published the way podman did it
  # (127.0.0.1:5275/5276 -> 8080) by the portmap CNI plugin.
  services.k3sApps = {
    # -- yt-dlp shim (search + stream resolution) --------------------------
    octo-yt-dlp-shim = {
      image = "ghcr.io/winters27/octo-yt-dlp-shim:${tag}";
      hostNetwork = false;
      ports = [
        {
          containerPort = 8080;
          hostPort = 5275;
          hostIP = "127.0.0.1";
        }
      ];
      volumes = [
        # YouTube downloads must land where Navidrome scans.
        "${musicDir}:/music"
        # yt-dlp binary outside the image: its update survives the recreation
        # of the pod (YouTube breaks an extractor every month).
        "${dataDir}/ytdlp-bin:/opt/ytdlp"
        "${dataDir}/ytdlp-cache:/root/.cache/yt-dlp"
        "${dataDir}/ytshim:/var/lib/ytshim"
      ];
      env = {
        # One thread per song playing from YouTube at the same time.
        SHIM_THREADS = "64";
        MAX_CONCURRENT_YTDLP = "3";
        # Slots background work (prewarm, star downloads) can never take, so
        # pressing play does not queue behind a batch.
        GATE_RESERVE_INTERACTIVE = "2";
        BG_GATE_WAIT_SEC = "10";
        SEARCH_CACHE_MAX = "1024";
        URL_CACHE_MAX = "512";
        URL_CACHE_TTL = "3600";
        # visionos hands out URLs that play at once; yt-dlp's default clients
        # only give a valid one after 4 to 14 s.
        YTDLP_PLAYER_CLIENT = "visionos";
        DOWNLOAD_ROOT = "/music";
        YTDLP_PATH = "/opt/ytdlp/yt-dlp";
        META_DB_PATH = "/var/lib/ytshim/meta.db";
      };
      limits.memory = "1Gi";
    };

    # -- octo-sonic: audio similarity (Sounds alike) + transitions ---------
    # Deliberately capped to one CPU and one song at a time: tower is CPU-only
    # and already runs marc's TTS stack. The first pass over the library takes
    # hours and is resumable (it pauses RADIO_SONIC_PAUSE_SECONDS between
    # songs); RADIO_SOUNDS_ALIKE=false in octo turns the radio off without
    # touching this pod, and `kubectl -n octo-sonic scale deploy --replicas=0`
    # takes the load off the CPU entirely.
    octo-sonic = {
      image = "ghcr.io/winters27/octo-sonic:${tag}";
      hostNetwork = false;
      ports = [
        {
          containerPort = 8080;
          hostPort = 5276;
          hostIP = "127.0.0.1";
        }
      ];
      volumes = ["${musicDir}:/music:ro"];
      podSecurityContext = {
        runAsUser = 65534; # nobody, the library is world-readable
        runAsGroup = 65534;
      };
      containerSecurityContext = {
        readOnlyRootFilesystem = true;
        allowPrivilegeEscalation = false;
        capabilities.drop = ["ALL"];
      };
      # --tmpfs=/tmp: emptyDir in memory, same effect.
      tmpfs = ["/tmp"];
      env = {
        MUSIC_ROOT = "/music";
        ANALYSE_CONCURRENCY = "1";
        SONIC_ENABLED = "true";
      };
      limits = {
        cpu = "1";
        memory = "2Gi";
      };
    };

    # -- Octo --------------------------------------------------------------
    # hostNetwork: Navidrome on 127.0.0.1:4533, the shim on 127.0.0.1:5275,
    # octo-sonic on 127.0.0.1:5276. No bridge, no DNS name, no firewall rule.
    # Octo binds its own port through ASPNETCORE_URLS below.
    # NOTE: podman ran it with --umask=002; a pod cannot set a umask, so
    # downloaded files land 644 root:media instead of 664 (readable by
    # navidrome/jellyfin, but not group-writable).
    octo = {
      image = "ghcr.io/winters27/octo:${tag}";
      ports = [{containerPort = 5274;}];
      volumes = [
        "${musicDir}:/music"
        "${dataDir}/config:/app/config"
      ];
      env = {
        ASPNETCORE_ENVIRONMENT = "Production";
        # Host networking: Octo must bind the host port itself. 5274 keeps the
        # same public contract (Pangolin target, tailnet clients).
        ASPNETCORE_URLS = "http://0.0.0.0:5274";
        TZ = "America/New_York"; # marc is in NYC; drives listening stats and the week grid

        # --- Navidrome upstream ---
        Subsonic__Url = "http://127.0.0.1:4533";
        # Explicit /music: auto-detection would adopt Navidrome's host path
        Subsonic__AutoDetectDownloadPath = "false";
        # Stream: nothing is cached on disk, the library is authoritative.
        Subsonic__StorageMode = "Stream";
        Subsonic__DownloadMode = "Track";
        # A heart downloads a permanent copy: from YouTube here (no slskd).
        Subsonic__DownloadSource = "YouTube";
        Subsonic__DownloadOnStar = "true";
        Subsonic__DownloadAlbumOnStar = "true";
        # A single song heart does not drag the whole album in.
        Subsonic__DownloadAlbumOnSongStar = "false";
        Subsonic__DownloadOnPlay = "false";
        # Never re-download an already present track.
        Subsonic__SkipOwnedSongs = "true";
        # Play the YouTube preview at once, never make a client wait for FLAC.
        Subsonic__WaitForLosslessOnPlay = "false";
        # Artist/Album, like the existing library.
        Subsonic__FolderStructure = "Organized";
        # The whole library is m4a: keep YouTube's AAC instead of re-encoding.
        Subsonic__YouTubeDownloadFormat = "M4A";
        Subsonic__ExplicitFilter = "All";
        # Search beyond the library (the core need).
        Subsonic__EnableSearchDiscovery = "true";
        Subsonic__EnableExternalPlaylists = "false";
        Subsonic__WaitForSearchDurations = "true";
        Subsonic__SearchDurationWaitMs = "1000";
        Subsonic__SearchLastFmWaitMs = "1000";
        Subsonic__SearchLibraryOnlyUpTo = "12";
        Subsonic__StreamSizeWarmPerMinute = "5";
        Subsonic__CoverCacheMb = "1024";
        Subsonic__CoverBadge = "true";
        Subsonic__SizeFlagClients = "Amperfy";
        Subsonic__RecordRequestedBy = "true";
        Subsonic__StarDownloadsForRequester = "false";
        Subsonic__EnableSyncCatalog = "true";
        Subsonic__SyncCatalogClients = "Symfonium";
        Subsonic__SyncCatalogMaxSongs = "1000";
        Library__DownloadPath = "/music";

        # --- YouTube preview ---
        YouTube__ShimUrl = "http://127.0.0.1:5275";

        # --- No Soulseek: no slskd container, no account, and Octo otherwise
        # logs "Soulseek not set; cannot authenticate to slskd" every minute.
        Soulseek__Enabled = "false";
        # Empty, not a URL to a container that does not exist: a set BaseUrl
        # still runs the hold resumer, which warns about /music/.octo-incoming.
        Soulseek__BaseUrl = "";
        Soulseek__VerifyDownloads = "true";
        Soulseek__SkipCoversAndInstrumentals = "true";
        Lidarr__BaseUrl = "";
        Spotiflac__Enabled = "false";
        # Prefetch (download the next songs as FLAC) has nothing to prefetch
        # from without Soulseek/Lidarr.
        Prefetch__Enabled = "false";

        # --- Radio (playlists + internet-radio streams, per listener) ---
        # Last.fm needs an API key; without one Octo still blends YouTube Music
        # and ListenBrainz, which need no key. See the skill notes.
        LastFm__EnableRadio = "true";
        LastFm__EnablePersonalizedStations = "true";
        LastFm__ExposeRadioAsPlaylists = "true";
        LastFm__ExposeRadioAsStreams = "true";
        LastFm__RadioCacheDurationHours = "24";
        LastFm__DiscoveryPercent = "35";
        LastFm__RefreshIntervalHours = "12";
        RadioSources__YouTubeMusic = "true";
        RadioSources__ListenBrainz = "true";
        RadioSources__ListenBrainzAlgorithm = "session_based_days_9000_session_300_contribution_5_threshold_15_limit_50_skip_30";
        RadioSources__ListenBrainzRadioMode = "easy";
        # The only source that works from the library itself: no key, no network.
        RadioSources__SoundsAlike = "true";
        RadioSources__SonicUrl = "http://127.0.0.1:5276";
        RadioSources__SonicPauseSeconds = "3";
        RadioSources__LearnFromListening = "true";

        # --- Generated playlists: what shows up in the Playlists tab ---
        # Popular right now + charts (read from Apple Music's public pages).
        GeneratedPlaylists__PopularNow = "true";
        # new, trending, then Apple genre ids: 18 hip-hop/rap, 14 pop,
        # 7 electronic, 21 rock. Empty would mean none.
        GeneratedPlaylists__Charts = "new,trending,18,14,7,21";
        GeneratedPlaylists__ChartCountry = "fr";
        # Mixes drawn from the library. Genres are dead until the library has
        # genre tags (it currently has none), decades and years work off the
        # release years, so they are the ones that will actually appear.
        GeneratedPlaylists__Enabled = "true";
        GeneratedPlaylists__Genres = "true";
        GeneratedPlaylists__Decades = "true";
        GeneratedPlaylists__Years = "true";
        GeneratedPlaylists__MaxYearPlaylists = "8";
        # Artist mixes lean on Last.fm for the "similar" half: no key, no mixes.
        GeneratedPlaylists__Artists = "false";
        GeneratedPlaylists__ArtistCount = "5";
        GeneratedPlaylists__CountryMixes = "false";
        GeneratedPlaylists__TrackCount = "60";
        GeneratedPlaylists__MaxPerArtist = "3";
        GeneratedPlaylists__CreateAt = "15";
        GeneratedPlaylists__RemoveBelow = "8";
        GeneratedPlaylists__MaxPlaylists = "20";
        GeneratedPlaylists__RefreshHours = "24";
        # Keep a share of each mix for tracks never played or just added.
        GeneratedPlaylists__NewShare = "15";
        GeneratedPlaylists__NewDays = "30";
        # Made for you, shown on the Octo apps' Home and as playlists.
        GeneratedPlaylists__NewReleases = "true";
        GeneratedPlaylists__Rediscover = "true";
        GeneratedPlaylists__DeepCuts = "true";
        GeneratedPlaylists__NewReleaseWeeks = "8";
        GeneratedPlaylists__NewReleaseArtists = "50";
        GeneratedPlaylists__RediscoverMonths = "6";
        GeneratedPlaylists__LikedSongs = "true";
        GeneratedPlaylists__LikedSongsMax = "500";

        # --- Imports (Spotify/other playlists) ---
        Imports__SongsPerHour = "20";
        Imports__RefreshHours = "6";

        # --- Genres: OFF (it rewrites tags in marc's files).
        # MusicBrainz as the fallback source means a backfill started by hand
        # from the dashboard can fill the empty genres without a Last.fm key.
        Genre__Enabled = "false";
        Genre__MaxGenres = "10";
        Genre__OnEmpty = "Clear";
        Genre__Fallback = "MusicBrainz";
        Genre__UnknownLabel = "Unknown";
        Genre__BackfillMaxConsecutiveFailures = "25";

        # --- Library actions (delete/replace files from playlists): OFF ---
        LibraryActions__Enabled = "false";
        LibraryActions__RatingsEnabled = "false";
        LibraryActions__DryRun = "true";

        # --- Metadata ---
        Metadata__Language = "fr";
        Metadata__AlbumFromTitle = "true";
        Metadata__UseCoverArtArchive = "true";
        Metadata__ReplaceVideoCovers = "true";
        Metadata__WriteCoverFile = "true";
        Metadata__EmbedFullSizeCovers = "false";
        Metadata__PreferOriginalAlbum = "true";
        Metadata__YearFromOriginalRelease = "true";
        Metadata__ReleaseDetailsLookup = "true";
        Metadata__ReplayGain = "true";
        # No animated art: Supersonic and aonsoku cannot play it. Upstream also
        # accepts "false"/"none" for off (AnimatedArtMode::parse), but "off"
        # must never go back here: remarshal emits it bare (`value: off`), the
        # k8s YAML parser reads a bool, and k3s rejected the whole Octo
        # manifest (EnvVar.value must be a string), leaving octo at 0 replicas.
        Metadata__AnimatedArt = "none";
        Metadata__FetchLyrics = "true";
        Metadata__LyricsBesideDownloads = "true";
        # lrclib and lyricsovh only: kugou/netease are unofficial APIs.
        Metadata__LyricsSources = "song,lrclib,lyricsovh";
        Metadata__PreferWordTimedLyrics = "true";
        Metadata__WriteLyricsBesideAllSongs = "false";
        Metadata__SaveLyricsTo = "beside";

        # --- Updates / admin / family / logs ---
        Updates__Check = "true";
        Updates__Repo = "winters27/octo";
        Admin__SignIn = "required";
        Family__Enabled = "false";
        "Logging__LogLevel__Microsoft.AspNetCore" = "Warning";
        "Logging__LogLevel__System.Net.Http.HttpClient" = "Warning";
      };
      limits.memory = "1Gi";
    };
  };

  # -- Persistent state ----------------------------------------------------
  # Octo config (settings.json written by the dashboard, admin recovery code,
  # cover cache, radio state) and yt-dlp caches (auto-updated binary,
  # durations database).
  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    "d ${dataDir}/config 0700 root root -"
    "d ${dataDir}/ytdlp-bin 0755 root root -"
    "d ${dataDir}/ytdlp-cache 0755 root root -"
    "d ${dataDir}/ytshim 0755 root root -"
  ];


  # -- Public exposure -----------------------------------------------------
  # octo.marcpartensky.com -> 127.0.0.1:5274. The navidrome domain stays
  # pointed at Navidrome: no existing client moves, Octo is added.
  # /rest/* and /share/* exit the SSO gate, otherwise the Subsonic clients
  # (Feishin, Symfonium, mobile apps) cannot follow the Pangolin redirect:
  # same constraint as for navidrome.
  services.newt.blueprint.proxy-resources.octo = {
    name = "octo";
    protocol = "http";
    full-domain = "octo.marcpartensky.com";
    auth.sso-enabled = true;
    auth.auto-login-idp = 1; # idp 1 = Zitadel
    rules = [
      {
        action = "allow";
        match = "path";
        value = "rest/*";
      }
      {
        action = "allow";
        match = "path";
        value = "share/*";
      }
      # The healthcheck below hits /health; behind the SSO gate that path
      # answers 302 to the Pangolin login and the target is marked unhealthy.
      {
        action = "allow";
        match = "path";
        value = "health";
      }
    ];
    targets = [
      {
        hostname = "127.0.0.1";
        port = 5274;
        method = "http";
        healthcheck = {
          enabled = true;
          hostname = "127.0.0.1";
          port = 5274;
          # / returns a 302 to /app/ ; /health answers 200 directly.
          path = "/health";
          scheme = "http";
          mode = "http";
          method = "GET";
          interval = 30;
          unhealthy-interval = 30;
          timeout = 5;
          healthy-threshold = 1;
          unhealthy-threshold = 3;
        };
      }
    ];
  };
}
