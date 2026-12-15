// Plasma runs each script in this folder once per user (a desktop's home keeps the record).
// This update replaces the user's pins once; Plasma does not apply it again after later changes.
const pins = [
    "applications:org.kde.dolphin.desktop",
    "applications:firefox-esr.desktop",
    "applications:element-desktop.desktop",
    "applications:com.nextcloud.desktopclient.nextcloud.desktop",
    "applications:vlc.desktop",
];
for (const panel of panels()) {
    for (const type of ["org.kde.plasma.icontasks", "org.kde.plasma.taskmanager"]) {
        for (const tasks of panel.widgets(type)) {
            tasks.currentConfigGroup = ["General"];
            tasks.writeConfig("launchers", pins);
        }
    }
}
