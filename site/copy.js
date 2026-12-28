// Click a command block, or its Copy button, to copy the commands.
for (const commands of document.querySelectorAll(".commands")) {
  const button = commands.querySelector(".copy-button");
  const label = button.querySelector("span");
  const block = commands.querySelector("pre");
  let reset;

  const copy = async () => {
    try {
      await navigator.clipboard.writeText(block.textContent);
      label.textContent = "Copied";
    } catch {
      // No clipboard access: select the commands so one key press copies them.
      getSelection().selectAllChildren(block);
      label.textContent = "Selected, now copy";
    }
    clearTimeout(reset);
    reset = setTimeout(() => { label.textContent = "Copy"; }, 2000);
  };

  button.addEventListener("click", copy);
  block.addEventListener("click", () => {
    // Leave a drag selection alone.
    if (getSelection().isCollapsed) copy();
  });
  block.classList.add("copyable");
  button.hidden = false;
}
