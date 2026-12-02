# Chrome Web Store extensions loaded by the agent browser: the Chrome side of
# marc's Zen addons. Shared by both consumers (the home module on macOS, the
# system module on Linux) so the list lives in one place. Adding one needs its
# ID and the CRX hash the build prints on a mismatch:
#   nix store prefetch-file --json '<crx url>'
#
# No uBlock Origin Lite and no Privacy Badger: their declarativeNetRequest
# rulesets are newer than this build ("Internal error while parsing rules"),
# and a failed load raises a modal alert that freezes the whole browser on
# macOS. Ad blocking happens at the DNS level (AdGuard) instead.
[
  { name = "bitwarden"; id = "nngceckbapebfimnlniiiahkandclblb"; hash = "sha256-W7/EQcarOCqGd7EzrqP8P/K67XzP5usbFhcbQpiTc/I="; }
  { name = "dark-reader"; id = "eimadpbcbfnmbkopoojfekhnkhdbieeh"; hash = "sha256-C3hXrpL9Ouq0KSu3VaoPEI3mtovBLxjQyH/nV83UCp0="; }
  { name = "sponsorblock"; id = "mnjggcdmjocbbbhaepdhchncahnbgone"; hash = "sha256-VYf+K2qZRhAcoN3nxu/nanVcXuW21uY9/EjH9zbNtP8="; }
  { name = "video-speed-controller"; id = "nffaoalbilbmmfgbnbgppjihopabppdk"; hash = "sha256-0APkGm69DsnHXrwnuBDspQO5+7JPCWpnu/QfBpGOZW0="; }
  { name = "video-downloadhelper"; id = "lmjnegcaeklhafolokijcfjliaokphfk"; hash = "sha256-YzZ1q06vxGpkXQVAWOzpM22grfMWYbsl34MtBKn/DpI="; }
  { name = "wappalyzer"; id = "gppongmhjkpfnbhagpmjfkannfbllamg"; hash = "sha256-IHX8wO0JyonUF6+1L71xOEhqmat/ZEx7EGibNjTLgOc="; }
  { name = "get-cookies-txt"; id = "cclelndahbckbenkjhflpdbgdldlbecc"; hash = "sha256-K7DpVES1k6UwQaOHhSgBF5ce9EBNHRgg2RH3ZXk5y3Y="; }
  { name = "moodle-buddy"; id = "nomahjpllnbcpbggnpiehiecfbjmcaeo"; hash = "sha256-4I8m92KZhF6mkXsoRjdfwHEqkNTsdqmHWmIKcgjJeg8="; }
  { name = "single-file"; id = "mpiodijhokgodhhofbcjdecpffjipkle"; hash = "sha256-9/whSg6Zo0UKTUMYfEZJo2gLY49JUbzZEZ+KONi9uPI="; }
  { name = "refined-github"; id = "hlepfoohegkhhmjieoechaddaejaokhf"; hash = "sha256-02S39HJ5fSmV7DihXwv1U7WxtFTtcerxI15Req/wCpo="; }
  { name = "return-youtube-dislike"; id = "gebbhagfogifgggkldgodflihgfeippi"; hash = "sha256-7Yos4N+2GIpAZtyQfbrEb0NWEw30UC/Du9zHqWWxE4M="; }
]
