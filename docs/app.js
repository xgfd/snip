(() => {
  const svg = document.getElementById("snipAnim");
  const pills = Array.from(document.querySelectorAll(".scene-pill"));

  const dragOverlay = document.getElementById("dragOverlay");
  const dragScrim = document.getElementById("dragScrim");
  const dragOuter = document.getElementById("dragOuter");
  const dragInner = document.getElementById("dragInner");
  const dragCrosshair = document.getElementById("dragCrosshair");
  const dragBadge = document.getElementById("dragBadge");
  const dragBadgeBg = document.getElementById("dragBadgeBg");
  const dragBadgeTxt = document.getElementById("dragBadgeTxt");

  const LOOP_MS = 10500;
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  const scenes = {
    chat: {
      multi: false,
      winTitle: "Google Chat",
      compTitle: "Google Chat",
      compSub: "Region · 288×104",
      target: "Weekly Status",
      prompt1: "draft a reply with the latest status",
      prompt2: "",
      agentLine1: "draft a reply with the latest status",
      agentLine2: "",
      replyHead: "Drafted concise reply",
      drags: [
        { start: 0.05, end: 0.17, hold: 0.19, x: 196, y: 200, w: 284, h: 100 }
      ],
      addBtnShift: 0
    },
    chart: {
      multi: false,
      winTitle: "Google Meet",
      compTitle: "Google Meet",
      compSub: "Region · 222×196",
      target: "Design Review",
      prompt1: "explain this diagram and any risks",
      prompt2: "",
      agentLine1: "explain this diagram and any risks",
      agentLine2: "",
      replyHead: "Architecture breakdown",
      drags: [
        { start: 0.05, end: 0.17, hold: 0.19, x: 196, y: 154, w: 222, h: 196 }
      ],
      addBtnShift: 0
    },
    app: {
      multi: true,
      winTitle: "My Web App — Chrome",
      compTitle: "2 Screenshots",
      compSub: "Google Chrome",
      target: "Frontend Repo",
      prompt1: "#1 turn this chart into 3 takeaway bullets",
      prompt2: "#2 put them in this summary card",
      agentLine1: "#1 turn this chart into 3 bullets",
      agentLine2: "#2 put them in this summary card",
      replyHead: "Updated SummaryCard.tsx",
      drags: [
        { start: 0.04, end: 0.14, hold: 0.16, x: 198, y: 212, w: 136, h: 82 },
        { start: 0.25, end: 0.34, hold: 0.36, x: 342, y: 212, w: 138, h: 82 }
      ],
      addBtnShift: 74
    }
  };

  const order = ["chat", "chart", "app"];
  let currentKey = "chat";
  let currentIdx = 0;
  let cycleStart = performance.now();

  function easeOutCubic(t) {
    return 1 - Math.pow(1 - t, 3);
  }

  function renderDrag(x, y, w, h, opacity) {
    dragOverlay.setAttribute("opacity", String(opacity));
    if (opacity <= 0.001) return;

    const rw = Math.max(1, w);
    const rh = Math.max(1, h);

    dragScrim.setAttribute(
      "d",
      `M0,0 H960 V520 H0 Z M${x.toFixed(1)},${y.toFixed(1)} h${rw.toFixed(1)} v${rh.toFixed(1)} h${(-rw).toFixed(1)} Z`
    );

    dragOuter.setAttribute("x", (x - 0.5).toFixed(1));
    dragOuter.setAttribute("y", (y - 0.5).toFixed(1));
    dragOuter.setAttribute("width", (rw + 1).toFixed(1));
    dragOuter.setAttribute("height", (rh + 1).toFixed(1));

    dragInner.setAttribute("x", (x + 0.5).toFixed(1));
    dragInner.setAttribute("y", (y + 0.5).toFixed(1));
    dragInner.setAttribute("width", Math.max(0, rw - 1).toFixed(1));
    dragInner.setAttribute("height", Math.max(0, rh - 1).toFixed(1));

    const cx = x + rw;
    const cy = y + rh;
    dragCrosshair.setAttribute("transform", `translate(${cx.toFixed(1)}, ${cy.toFixed(1)})`);

    const label = `${Math.round(rw)} × ${Math.round(rh)}`;
    dragBadgeTxt.textContent = label;
    const bw = Math.max(54, label.length * 6.2 + 12);
    dragBadgeBg.setAttribute("width", bw.toFixed(1));
    dragBadgeTxt.setAttribute("x", (12 + bw / 2).toFixed(1));
    dragBadge.setAttribute("transform", `translate(${cx.toFixed(1)}, ${cy.toFixed(1)})`);
  }

  function tick(now) {
    if (reducedMotion) {
      dragOverlay.setAttribute("opacity", "0");
      return;
    }

    const elapsed = now - cycleStart;
    if (elapsed >= LOOP_MS) {
      const nextKey = order[(currentIdx + 1) % order.length];
      applyScene(nextKey, true);
      requestAnimationFrame(tick);
      return;
    }

    const p = elapsed / LOOP_MS;
    const s = scenes[currentKey];
    let activeDrag = null;

    for (const d of s.drags) {
      if (p >= d.start && p <= d.hold) {
        activeDrag = d;
        break;
      }
    }

    if (s.multi) {
      const hasSecond = p >= 0.35;
      document.getElementById("compTitle").textContent = hasSecond ? "2 Screenshots" : "Google Chrome";
      document.getElementById("compSub").textContent = hasSecond ? "Google Chrome" : "Region · 136×82";
      document.getElementById("addSnipBtn").setAttribute("transform", hasSecond ? "translate(74, 0)" : "");
    }

    if (activeDrag) {
      const raw = Math.min(1, Math.max(0, (p - activeDrag.start) / (activeDrag.end - activeDrag.start)));
      const t = easeOutCubic(raw);
      const w = 6 + (activeDrag.w - 6) * t;
      const h = 6 + (activeDrag.h - 6) * t;
      renderDrag(activeDrag.x, activeDrag.y, w, h, 1);
    } else {
      dragOverlay.setAttribute("opacity", "0");
    }

    requestAnimationFrame(tick);
  }

  function applyScene(key, restartAnim = true) {
    const s = scenes[key];
    if (!s || !svg) return;
    currentKey = key;
    currentIdx = order.indexOf(key);
    cycleStart = performance.now();

    svg.dataset.scene = key;
    svg.dataset.multi = String(s.multi);

    document.getElementById("leftWinTitle").textContent = s.winTitle;
    document.getElementById("compTitle").textContent = s.compTitle;
    document.getElementById("compSub").textContent = s.compSub;
    document.getElementById("compTarget").textContent = s.target;
    document.getElementById("compPrompt1").textContent = s.prompt1;
    document.getElementById("compPrompt2").textContent = s.prompt2;
    document.getElementById("agentPromptLine1").textContent = s.agentLine1;
    document.getElementById("agentPromptLine2").textContent = s.agentLine2;
    document.getElementById("agentReplyHead").textContent = s.replyHead;

    document.getElementById("addSnipBtn").setAttribute(
      "transform",
      s.addBtnShift ? `translate(${s.addBtnShift}, 0)` : ""
    );

    pills.forEach((p) => {
      const active = p.dataset.scene === key;
      p.classList.toggle("active", active);
      p.setAttribute("aria-selected", String(active));
    });

    if (restartAnim) {
      svg.classList.add("restarting");
      void svg.getBoundingClientRect();
      svg.classList.remove("restarting");
    }
  }

  pills.forEach((pill) => {
    pill.addEventListener("click", () => {
      applyScene(pill.dataset.scene, true);
    });
  });

  applyScene("chat", false);
  requestAnimationFrame(tick);
})();
