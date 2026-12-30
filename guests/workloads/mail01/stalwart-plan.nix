{ lib }:
let
  basePlan = builtins.readFile ./stalwart-plan.ndjson;
  zimbra = builtins.fromJSON (builtins.readFile ./zimbra-recipients.json);
  addresses = lib.concatLists (lib.mapAttrsToList (mailbox: aliases: [ mailbox ] ++ aliases) zimbra);
  scriptName = "mail01-reject-unknown-recipient";
  infoForwardList = "info-forward@scottsdaleflyingclub.org";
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
      { "if" = "is_local_domain(rcpt_domain)"; "then" = "'zimbra'"; }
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
  # schwim@zxerex.com (a Zimbra forward) is deliberately not included.
  mailingListPlan = [
    {
      "@type" = "upsert";
      object = "MailingList";
      matchOn = [ "name" "domainId" ];
      value."sfc-info-forward" = {
        name = "info-forward";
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

  # Public mail cutover. HELO/EHLO and the SMTP greeting use
  # server.bitrail.com, because the PTR of 184.183.25.50 (mail01's future
  # public IP) is server.bitrail.com and Cox cannot change it for now. The MX
  # stays smtp.bitrail.com. If Cox later sets the PTR to smtp.bitrail.com,
  # change this one value to smtp.bitrail.com.
  # While outbound mail still relays through zimbra01, this name is only seen
  # by zimbra01 on the LAN, which does not check it.
  publicHeloHostname = "server.bitrail.com";
  hostnamePlan = [
    {
      "@type" = "update";
      object = "SystemSettings";
      value.defaultHostname = publicHeloHostname;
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
        "else" = "'zimbra'";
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
basePlan + lib.concatMapStrings (p: builtins.toJSON p + "\n") (principalPlan ++ mailingListPlan ++ gregMembershipPlan ++ routingAndRecipientPlan ++ hostnamePlan ++ dkimPlan)
