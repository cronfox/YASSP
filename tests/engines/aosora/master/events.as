function OnBoot {
    return "\0YASSP-boot\e";
}

function OnTest {
    return "\0YASSP-{Shiori.Reference[0]}\e";
}

function OnClose {
    return "\-";
}
