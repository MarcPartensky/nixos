# hugues-switch : coupe-circuit a distance

Permet a Hugues de couper l'acces de Marc a son PC Windows (tunnel SSH, IA
locale, bureau partage) depuis son telephone, et de le retablir.

## Chaine

```
app Android  ->  https://switch.marcpartensky.com   (Pangolin/newt, SSO off)
             ->  relais, 127.0.0.1:9145            (ce module)
             ->  ssh -L 2299:127.0.0.1:2284        (hugues-switch-forward)
             ->  anywhere:2284                     (ssh -R ouvert par le PC)
             ->  PC:8099 switch-api.ps1            (jeton X-Token)
             ->  hermes-access.ps1 -Action Status|On|Off
```

Le relais ne detient aucun shell sur le PC : l'API du PC n'expose que
`Status`, `On` et `Off`. Le tunnel inverse du PC (port 2284) utilise une cle SSH
differente de celle du tunnel d'acces (2280), donc `-Action Off` ne coupe pas le
canal qui permet de reactiver.

## Authentification

Un seul mot de passe (choix de Marc), verifie contre un hash PBKDF2-SHA256 dans
`secrets/hugues-switch.yml`. Un login rend un jeton Bearer, stocke cote app dans
le keystore Android. Les sessions vivent dans `/var/lib/hugues-switch/sessions.json`.

Pangolin ne fait pas de SSO sur ce domaine : l'app porte son propre mot de passe,
et le relais reste injoignable sans jeton.

## Cote Windows

Scripts et installateur : `hugues-lab/remote-switch/` dans le workspace hermes.
Taches planifiees `HermesSwitchApi` et `HermesSwitchTunnel` (SYSTEM, au demarrage).

## Piege connu : session sshd orpheline sur anywhere

Si le PC est coupe brutalement (kill du client ssh sans FIN), `sshd` sur anywhere
garde la session et le port 2280 reste ecoute mais ne repond plus
(`Connection timed out during banner exchange`). Le tunnel du PC ne peut plus se
lier et l'acces de Marc ne revient pas, meme apres `On`.

Reparation, a la main :

```bash
ssh anywhere 'ss -ltnp | grep 2280'   # relever le pid
ssh anywhere 'kill <pid>'             # le tunnel du PC se rebinde en < 15 s
```

`ClientAliveInterval 30` + `ClientAliveCountMax 3` dans le sshd de anywhere
supprimerait la fenetre (a faire lors d'un deploiement du VPS, pas depuis ce module).

## Reouverture quotidienne du tunnel (cote PC)

En semaine a 09:00, l'acces de Marc est rouvert automatiquement sur le PC, sauf si
Hugues se sert physiquement de la machine. Ce planning vit **sur le PC**, pas sur
tower : quand l'acces est coupe, tower n'a aucun canal vers la machine (le tunnel
inverse a disparu), alors que le PC peut toujours observer son propre clavier et
relancer sa tache de tunnel.

Source versionnee : `windows/` (deploye par `scp` + `schtasks`, pas par Nix).

```
install-reopen.ps1            une fois, en admin : copie les scripts, pose les ACL, cree les taches
presence-idle.ps1             tourne DANS la session de Hugues : secondes d'inactivite clavier/souris
hermes-tunnel-reopen.ps1      tache SYSTEM : decide puis rouvre le tunnel
C:\ProgramData\hermes-switch\reopen\    scripts deployes + reopen.log + last-run.json
```

| tache | compte | declencheur | role |
|---|---|---|---|
| `HermesPresenceIdle` | hugue, interactif, highest | aucun (lancee a la demande) | repond `presence.json` : inactivite en secondes |
| `HermesTunnelReopen` | SYSTEM, highest | hebdo lun-ven 09:00 | lit la presence, puis `Enable`+`Start` de `HermesTunnel` |

Regles tenues par le script :

- il ne touche **que** `HermesTunnel` : pas `HermesLLM`, pas `HermesVnc*`, donc
  pas de GPU ni de bureau partage ouverts chaque matin ; il ne reecrit jamais la
  definition d'une tache, il l'active et la demarre ;
- inactivite < 900 s (15 min) = Hugues est devant l'ecran, on ne rouvre pas ;
- si le client ssh du tunnel tourne deja, il se contente de reactiver la tache
  (le declencheur d'ouverture de session est ainsi rearme) sans lancer un second
  `run.ps1` : deux clients se disputeraient `-R 2280` ;
- aucune session interactive (personne d'ouvert) = personne devant l'ecran, donc
  reouverture.

Verifier depuis tower :

```bash
ssh wintun 'Get-Content C:\ProgramData\hermes-switch\reopen\last-run.json'
ssh wintun 'Get-Content C:\ProgramData\hermes-switch\reopen\reopen.log -Tail 20'
ssh wintun 'Get-ScheduledTask HermesTunnelReopen | Select TaskName,State'
```

Piege mesure : `WTSSessionInfoEx.LastInputTime` (l'API cross-session) vaut **0 en
permanence** sur ce PC, meme lu par SYSTEM. L'inactivite ne se mesure donc que
depuis la session elle-meme (`GetLastInputInfo`), d'ou la tache intermediaire.

