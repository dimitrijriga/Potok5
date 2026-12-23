# Merge 1C's flat ChildObjects registry by object identity. Inputs are Git stages 1, 2 and 3.
function fail(message) {
    print "Configuration.xml: " message > "/dev/stderr"
    failed = 1
    exit 1
}

FNR == 1 {
    file++
}

/^[[:space:]]*<ChildObjects>[[:space:]]*$/ {
    if (++blocks[file] != 1)
        fail("more than one ChildObjects block")
    inside = 1
    next
}

/^[[:space:]]*<\/ChildObjects>[[:space:]]*$/ {
    if (!inside)
        fail("unexpected closing ChildObjects tag")
    inside = 0
    closed[file] = 1
    next
}

inside {
    key = $0
    sub(/^[[:space:]]+/, "", key)
    sub(/[[:space:]]+$/, "", key)
    if (key !~ /^<[A-Za-z][A-Za-z0-9]*>[^<>]+<\/[A-Za-z][A-Za-z0-9]*>$/)
        fail("unsupported ChildObjects entry")
    tag = substr(key, 2, index(key, ">") - 2)
    closing = "</" tag ">"
    if (substr(key, length(key) - length(closing) + 1) != closing)
        fail("mismatched object tags")
    if ((file, key) in entries)
        fail("duplicate ChildObjects entry")
    entries[file, key] = $0
    keys[file, ++count[file]] = key
    position[file, key] = count[file]
}

END {
    if (failed)
        exit 1
    if (file != 3 || !closed[1] || !closed[2] || !closed[3])
        fail("missing or incomplete ChildObjects block")

    # Refuse to guess how to apply a source reorder during a conflict.
    previous = 0
    for (i = 1; i <= count[3]; i++) {
        key = keys[3, i]
        if ((1, key) in position) {
            if (position[1, key] < previous)
                fail("the source reordered existing ChildObjects entries")
            previous = position[1, key]
        }
    }

    # Keep target entries unless the source explicitly deleted them.
    for (i = 1; i <= count[2]; i++) {
        key = keys[2, i]
        if (!((1, key) in entries) || ((3, key) in entries))
            keep[key] = 1
    }

    # Anchor source additions to the nearest surviving following entry.
    anchor = ""
    for (i = count[3]; i >= 1; i--) {
        key = keys[3, i]
        if (key in keep)
            anchor = key
        else if (!((1, key) in entries))
            additions[anchor] = entries[3, key] "\n" additions[anchor]
    }

    for (i = 1; i <= count[2]; i++) {
        key = keys[2, i]
        if (key in keep)
            printf "%s%s\n", additions[key], entries[2, key]
    }
    printf "%s", additions[""]
}
