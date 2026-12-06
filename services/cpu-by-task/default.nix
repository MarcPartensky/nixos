# hcpu: CPU usage of the host, broken down by task at five granularities
# (machine -> cgroup slice -> Hermes instance -> process -> thread).
#
# Pure /proc reader, no root needed, never signals anything. Installed in the
# system profile so marc (and the hermes agent) can type `hcpu` on any host.
{ lib, stdenv, python3, makeWrapper }:

stdenv.mkDerivation {
  pname = "cpu-by-task";
  version = "1.0.0";

  src = ./.;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 cpu-by-task.py $out/share/cpu-by-task/cpu-by-task.py
    makeWrapper ${python3}/bin/python3 $out/bin/hcpu \
      --add-flags "-u $out/share/cpu-by-task/cpu-by-task.py"
    runHook postInstall
  '';

  meta = {
    description = "CPU usage of the host broken down by task, in 5 granularities";
    mainProgram = "hcpu";
    platforms = lib.platforms.linux;
  };
}
