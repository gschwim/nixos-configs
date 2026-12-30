require ["copy", "editheader", "variables", "regex"];

# Original sender, from the From header as delivered.
set "orig_addr" "";
set "orig_name" "";
if header :regex "From" "^[ \t]*\"?(.*?)\"?[ \t]*<([^<>]+)>" {
  set "orig_name" "${1}";
  set "orig_addr" "${2}";
} elsif header :regex "From" "<([^<>]+)>" {
  set "orig_addr" "${1}";
} elsif header :regex "From" "^[ \t]*([^ \t<>()]+@[^ \t<>()]+)" {
  set "orig_addr" "${1}";
}
if string :is "${orig_name}" "" {
  set "orig_name" "${orig_addr}";
}
if not string :is "${orig_addr}" "" {
  deleteheader "From";
  addheader "From" "\"${orig_name} via info@\" <info@scottsdaleflyingclub.org>";
  deleteheader "Reply-To";
  addheader "Reply-To" "${orig_addr}";
}

# One redirect to the internal forwarding list; :copy keeps the message in info@.
# The list name has no '-' or '+': sub-addressing would strip it back to info@.
redirect :copy "infoforward@scottsdaleflyingclub.org";
