{ lib }:
let
  basePlan = builtins.readFile ./stalwart-plan.ndjson;
  zimbra = builtins.fromJSON (builtins.readFile ./zimbra-recipients.json);
  addresses = lib.concatLists (lib.mapAttrsToList (mailbox: aliases: [ mailbox ] ++ aliases) zimbra);
  scriptName = "mail01-reject-unknown-recipient";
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

  rules =
    [ (allow "!is_local_domain(rcpt_domain)") ]
    ++ map (f: allow "${f.when} && is_local_address(${f.address})") forms
    ++ lib.optionals (addresses != [ ]) (map
      (f: allow "${trusted} && ${f.when} && is_intersect(${f.address}, ${zimbraList})")
      forms);

  recipientPlan = [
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
        match = lib.listToAttrs (lib.imap0 (i: r: lib.nameValuePair (toString i) r) rules);
        "else" = "'${scriptName}'";
      };
    }
  ];
in
assert lib.assertMsg (lib.all (a: builtins.match "[a-z0-9._]+@[a-z0-9.-]+" a != null) addresses)
  "zimbra-recipients.json must contain lowercase email addresses";
basePlan + lib.concatMapStrings (p: builtins.toJSON p + "\n") recipientPlan
