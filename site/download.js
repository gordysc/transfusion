// Keep the releases page available before the first DMG or if GitHub is unavailable.
fetch("https://api.github.com/repos/gordysc/transfusion/releases/latest")
  .then(response => response.ok ? response.json() : null)
  .then(release => {
    const name = "Transfusion-universal.dmg";
    if (!release?.assets.some(asset => asset.name === name)) return;
    const link = document.getElementById("download");
    link.href = "https://github.com/gordysc/transfusion/releases/latest/download/" + name;
    link.textContent = "Download for macOS";
  })
  .catch(() => {});
