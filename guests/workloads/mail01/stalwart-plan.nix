{ lib }:
let
  basePlan = builtins.readFile ./stalwart-plan.ndjson;
  zimbra = builtins.fromJSON (builtins.readFile ./zimbra-recipients.json);
  addresses = lib.concatLists (lib.mapAttrsToList (mailbox: aliases: [ mailbox ] ++ aliases) zimbra);
  scriptName = "mail01-reject-unknown-recipient";
  infoForwardList = "infoforward@scottsdaleflyingclub.org";
  localPart = "email_part(rcpt, 'local')";
  hasDash = "contains(${localPart}, '-')";
  hasPlus = "contains(${localPart}, '+')";

  # Same normalization as the custom sub-addressing on the local domains.
  forms = [
    { when = hasDash; address = "(split_once(${localPart}, '-')[0] + '@' + rcpt_domain)"; }
    { when = "!${hasDash} && ${hasPlus}"; address = "(split_once(${localPart}, '+')[0] + '@' + rcpt_domain)"; }
    { when = "!${hasDash} && !${hasPlus}"; address = "rcpt"; }
  ];

  # Authenticated submissions (SMTP and Bulwark/JMAP) and mail originating on
  # mail01 itself. zimbra01 is deliberately absent: it carries outside mail in.
  trusted = "(!is_empty(authenticated_as) || is_ip_in_cidr(remote_ip, '127.0.0.0/8') || remote_ip == '::1' || remote_ip == '172.16.6.105')";
  zimbraList = "[" + lib.concatMapStringsSep ", " (a: "'${a}'") addresses + "]";
  allow = condition: { "if" = condition; "then" = "false"; };

  # Local addresses still listed in zimbra-recipients.json are pre-seeded on
  # mail01 for migration backfill but have not cut over yet:
  # - Authenticated/local senders may send to them, and MtaOutboundStrategy
  #   relays those messages to zimbra01 so users keep receiving mail on Zimbra.
  # - Untrusted inbound (including zimbra01) is still rejected until the user
  #   is removed from zimbra-recipients.json at cutover.
  rcptRules =
    [ (allow "!is_local_domain(rcpt_domain)") ]
    ++ lib.optionals (addresses != [ ]) (map
      (f: allow "${trusted} && ${f.when} && is_intersect(${f.address}, ${zimbraList})")
      forms)
    # The info@ forwarding list is only reached by info@'s own Sieve redirect,
    # which is queued internally and never passes the RCPT TO stage. Nobody may
    # post to it over SMTP, trusted senders included.
    ++ [ { "if" = "is_local_domain(rcpt_domain) && is_intersect(rcpt, ['${infoForwardList}'])"; "then" = "'${scriptName}'"; } ]
    ++ map (f:
      allow (if addresses != [ ]
        then "${f.when} && is_local_address(${f.address}) && !is_intersect(${f.address}, ${zimbraList})"
        else "${f.when} && is_local_address(${f.address})")
    ) forms;

  routeRules =
    lib.optionals (addresses != [ ]) (map
      (f: { "if" = "${f.when} && is_intersect(${f.address}, ${zimbraList})"; "then" = "'zimbra'"; })
      forms)
    ++ [
      { "if" = "is_local_address(rcpt)"; "then" = "'local'"; }
      # Direct send: an address in a local domain that is not a local
      # account is delivered locally, where it bounces, instead of being
      # relayed to zimbra01.
      { "if" = "is_local_domain(rcpt_domain)"; "then" = "'local'"; }
    ];

  mkUser = { name, domain, description, aliases ? [ ], sfc ? false, groups ? [ ] }:
    {
      "@type" = "User";
      inherit name description;
      domainId = "#${domain}";
      roles = if sfc
        then { "@type" = "Custom"; roleIds = { "#sfc-user" = true; }; }
        else { "@type" = "User"; };
      permissions = { "@type" = "Inherit"; };
      encryptionAtRest = { "@type" = "Disabled"; };
      timeZone = "America/Phoenix";
    }
    // lib.optionalAttrs (aliases != [ ]) {
      aliases = lib.listToAttrs (lib.imap0 (i: a: lib.nameValuePair (toString i) {
        name = a.name;
        domainId = "#${a.domain}";
      }) aliases);
    }
    // lib.optionalAttrs (groups != [ ]) {
      memberGroupIds = lib.listToAttrs (map (g: lib.nameValuePair "#${g}" true) groups);
    };

  # Pre-seeded remaining Zimbra principals. Passwords are intentionally omitted
  # (unset until cutover) so no one signs in early, no passwords sit in git or
  # on disk, and re-running mail01-stalwart-apply never overwrites a user's
  # password after they set one.
  principalPlan = [
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value = {
        "sfc-info" = {
          "@type" = "Group";
          name = "info";
          domainId = "#scottsdaleflyingclub.org";
          description = "Scottsdale Flying Club Info";
          aliases = {
            "0" = { name = "accountspayable"; domainId = "#scottsdaleflyingclub.org"; };
            "1" = { name = "president"; domainId = "#scottsdaleflyingclub.org"; };
            "2" = { name = "payments"; domainId = "#scottsdaleflyingclub.org"; };
            "3" = { name = "ap"; domainId = "#scottsdaleflyingclub.org"; };
          };
          roles = { "@type" = "Default"; };
          permissions = { "@type" = "Inherit"; };
          timeZone = "America/Phoenix";
        };
      };
    }
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value = {
        "eschwim" = mkUser {
          name = "eschwim";
          domain = "bitrail.com";
          description = "Elise Schwimer";
          aliases = [
            { name = "eely"; domain = "bitrail.com"; }
            { name = "eely"; domain = "7e7.co"; }
          ];
        };
        "kschwimer" = mkUser {
          name = "kschwimer";
          domain = "bitrail.com";
          description = "Kevin Schwimer";
        };
        "will" = mkUser {
          name = "will";
          domain = "bitrail.com";
          description = "Will Dowdell";
        };
        "ally" = mkUser {
          name = "ally";
          domain = "bitrail.com";
          description = "Ally Dowdell";
        };
        "ryan" = mkUser {
          name = "ryan";
          domain = "bitrail.com";
          description = "Ryan Schwimer";
        };
        "ellen" = mkUser {
          name = "ellen";
          domain = "bitrail.com";
          description = "Ellen Burns";
        };
        "charlie" = mkUser {
          name = "charlie";
          domain = "bitrail.com";
          description = "Charlie";
        };
        "ted-sfc" = mkUser {
          name = "ted";
          domain = "scottsdaleflyingclub.org";
          description = "Ted Dryden";
          sfc = true;
          groups = [ "sfc-info" ];
        };
        "jcorreia-sfc" = mkUser {
          name = "jcorreia";
          domain = "scottsdaleflyingclub.org";
          description = "John Correia";
          sfc = true;
        };
      };
    }
  ];

  # info@ forwarding list: exactly the three outside recipients Greg chose.
  # The name must not contain '-' or '+': the domains' custom sub-addressing
  # cuts the local part at the first '-' or '+', so "info-forward@" was
  # delivered to info@ itself and the redirect looped (2026-12-30).
  # schwim@zxerex.com (a Zimbra forward) is deliberately not included.
  mailingListPlan = [
    {
      "@type" = "upsert";
      object = "MailingList";
      matchOn = [ "name" "domainId" ];
      value."sfc-infoforward" = {
        name = "infoforward";
        domainId = "#scottsdaleflyingclub.org";
        description = "info@ outside forwards (reached only by info@'s Sieve redirect)";
        recipients = {
          "John@activeselfprotection.com" = true;
          "theodoredryden@gmail.com" = true;
          "gschwim@gmail.com" = true;
        };
      };
    }
  ];

  # Greg reads info@ through the shared group mailbox; no separate Inbox copy.
  # "j" is Greg's existing membership in the schwim@7e7.co group, kept as is.
  gregMembershipPlan = [
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value.schwim = {
        "@type" = "User";
        name = "schwim";
        domainId = "#bitrail.com";
        memberGroupIds = {
          "j" = true;
          "#sfc-info" = true;
        };
      };
    }
  ];

  # pepper@ also receives pepper@7e7.co and pepper@scottsdaleflyingclub.org.
  # Keep the existing pepper.mira alias. Sub-addressing on each domain still
  # delivers pepper+<anything>@ and pepper-<anything>@ to pepper@.
  # App passwords are not declared here.
  pepperAddressPlan = [
    {
      "@type" = "upsert";
      object = "Account";
      matchOn = [ "name" "domainId" ];
      value.pepper = {
        "@type" = "User";
        name = "pepper";
        domainId = "#bitrail.com";
        # Eight bots have separate app passwords on pepper@ (default quota: 5).
        quotas.maxAppPasswords = 12;
        # "j" is Pepper's existing membership in the schwim@7e7.co group.
        # sfc-info shares the info@scottsdaleflyingclub.org mailbox (approved
        # 2026-12-30). Group mail stays in the group mailbox; it is not copied
        # to members' own inboxes.
        memberGroupIds = {
          "j" = true;
          "#sfc-info" = true;
        };
        # Stalwart accepts a plus address as a sender only when it is an exact
        # alias, so each bot's pepper+<bot>@ address is declared on all three domains.
        aliases = lib.listToAttrs (lib.imap0 (i: a: lib.nameValuePair (toString i) a) (
          [
            { name = "pepper.mira"; domainId = "#bitrail.com"; }
            { name = "pepper"; domainId = "#7e7.co"; }
            { name = "pepper"; domainId = "#scottsdaleflyingclub.org"; }
            # Authelia on web01 sends as authelia@bitrail.com through an
            # "authelia-mail" app password on pepper@ (approved by Pepper
            # 2026-12-30). Stalwart only accepts a From address that is the
            # account or an exact alias.
            { name = "authelia"; domainId = "#bitrail.com"; }
          ]
          ++ lib.concatMap (bot: map (domain: {
            name = "pepper+${bot}";
            domainId = "#${domain}";
          }) [ "bitrail.com" "7e7.co" "scottsdaleflyingclub.org" ])
            [ "finn" "avi" "mira" "doc" "sparks" "homer" "tracy" "design" ]
        ));
      };
    }
  ];

  # DKIM: Stalwart generated keys for each local domain on 2026-12-28
  # (dkimManagement Automatic, selectors v1-rsa-20261228 and
  # v1-ed25519-20261228). The private keys stay in Stalwart's database and are
  # never written to the repo. This pins the live signing rule: authenticated
  # submissions from a local domain are signed with that domain.
  dkimPlan = [
    {
      "@type" = "update";
      object = "MtaStageData";
      value.dkimSignDomain = {
        match."0" = {
          "if" = "is_local_domain(sender_domain) && !is_empty(authenticated_as)";
          "then" = "sender_domain";
        };
        "else" = "false";
      };
    }
  ];

  routingAndRecipientPlan = [
    {
      "@type" = "update";
      object = "MtaOutboundStrategy";
      value.route = {
        match = lib.listToAttrs (lib.imap0 (i: r: lib.nameValuePair (toString i) r) routeRules);
        # Direct send: deliver to remote domains by MX lookup from mail01
        # itself, no longer through the zimbra01 relay.
        "else" = "'mx'";
      };
    }
    {
      "@type" = "upsert";
      object = "SieveSystemScript";
      matchOn = [ "name" ];
      value.${scriptName} = {
        name = scriptName;
        description = "Reject unknown recipients in local domains at SMTP RCPT TO";
        isActive = true;
        contents = ''
          require ["reject"];
          reject "550 5.1.1 Mailbox does not exist.";
        '';
      };
    }
    {
      "@type" = "update";
      object = "MtaStageRcpt";
      value.script = {
        match = lib.listToAttrs (lib.imap0 (i: r: lib.nameValuePair (toString i) r) rcptRules);
        "else" = "'${scriptName}'";
      };
    }
  ];
in
assert lib.assertMsg (lib.all (a: builtins.match "[a-z0-9._]+@[a-z0-9.-]+" a != null) addresses)
  "zimbra-recipients.json must contain lowercase email addresses";
basePlan + lib.concatMapStrings (p: builtins.toJSON p + "\n") (principalPlan ++ mailingListPlan ++ gregMembershipPlan ++ pepperAddressPlan ++ routingAndRecipientPlan ++ dkimPlan)
