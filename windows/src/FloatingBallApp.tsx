import React, { useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import {
  RotateCcw,
  FastForward,
  EyeOff,
  List,
  Volume2,
  VolumeX,
  ArchiveRestore,
  X,
  Gamepad2,
} from "lucide-react";
import type { FloatingBallStateDto } from "./types";

export const FloatingBallApp: React.FC = () => {
  const [state, setState] = useState<FloatingBallStateDto>({
    isExpanded: false,
    isDockedRight: true,
    isMuted: false,
    gameTitle: "",
  });
  const [hovered, setHovered] = useState(false);

  const draggingRef = useRef(false);
  const didMoveRef = useRef(false);
  const startPtRef = useRef({ x: 0, y: 0 });
  const autoCollapseTimer = useRef<number | null>(null);

  const syncState = async () => {
    try {
      const s = await invoke<FloatingBallStateDto>("floating_ball_get_state");
      setState(s);
    } catch {
      // ignore
    }
  };

  useEffect(() => {
    syncState();
    const unlistenPromise = listen("filebox://ball-updated", () => {
      syncState();
    });
    return () => {
      unlistenPromise.then((fn) => fn());
    };
  }, []);

  useEffect(() => {
    if (autoCollapseTimer.current) {
      window.clearTimeout(autoCollapseTimer.current);
      autoCollapseTimer.current = null;
    }
    if (state.isExpanded && !hovered) {
      autoCollapseTimer.current = window.setTimeout(async () => {
        try {
          const next = await invoke<FloatingBallStateDto>("floating_ball_set_expanded", {
            expanded: false,
          });
          setState(next);
        } catch {
          // ignore
        }
      }, 3800);
    }
    return () => {
      if (autoCollapseTimer.current) {
        window.clearTimeout(autoCollapseTimer.current);
      }
    };
  }, [state.isExpanded, hovered]);

  const handleOrbPointerDown = (e: React.PointerEvent<HTMLButtonElement>) => {
    e.currentTarget.setPointerCapture(e.pointerId);
    draggingRef.current = true;
    didMoveRef.current = false;
    startPtRef.current = { x: e.screenX, y: e.screenY };
  };

  const handleOrbPointerMove = async (e: React.PointerEvent<HTMLButtonElement>) => {
    if (!draggingRef.current) return;
    const dist = Math.hypot(
      e.screenX - startPtRef.current.x,
      e.screenY - startPtRef.current.y
    );
    if (!didMoveRef.current && dist >= 5) {
      didMoveRef.current = true;
      await invoke("floating_ball_drag_start");
    }
    if (didMoveRef.current) {
      await invoke("floating_ball_drag_move");
    }
  };

  const handleOrbPointerUp = async (e: React.PointerEvent<HTMLButtonElement>) => {
    if (!draggingRef.current) return;
    draggingRef.current = false;
    try {
      e.currentTarget.releasePointerCapture(e.pointerId);
    } catch {
      // ignore
    }
    if (didMoveRef.current) {
      didMoveRef.current = false;
      const next = await invoke<FloatingBallStateDto>("floating_ball_drag_end");
      setState(next);
    } else {
      const next = await invoke<FloatingBallStateDto>("floating_ball_set_expanded", {
        expanded: null,
      });
      setState(next);
    }
  };

  const sendCmd = async (cmd: string) => {
    await invoke("send_session_command", { cmd });
    await syncState();
  };

  const orbButton = (
    <button
      type="button"
      onPointerDown={handleOrbPointerDown}
      onPointerMove={handleOrbPointerMove}
      onPointerUp={handleOrbPointerUp}
      title={state.gameTitle ? `FileBox 悬浮辅助 (${state.gameTitle})` : "FileBox 悬浮辅助"}
      className="w-12 h-12 rounded-full bg-slate-900/85 backdrop-blur-md border border-white/30 shadow-lg flex items-center justify-center text-white hover:border-indigo-400/70 active:scale-95 transition shrink-0 cursor-pointer"
    >
      {state.isExpanded ? <X className="w-5 h-5" /> : <Gamepad2 className="w-5 h-5 text-teal-300" />}
    </button>
  );

  const capsuleMenu = (
    <div className="flex items-center gap-1 px-2.5 py-1.5 rounded-full bg-slate-900/88 backdrop-blur-md border border-white/25 shadow-xl text-slate-100">
      <HudBtn icon={<RotateCcw className="w-3.5 h-3.5" />} label="回退" onClick={() => sendCmd("ROLLBACK")} />
      <HudBtn icon={<FastForward className="w-3.5 h-3.5" />} label="快进" onClick={() => sendCmd("SKIP")} />
      <HudBtn icon={<EyeOff className="w-3.5 h-3.5" />} label="隐藏UI" onClick={() => sendCmd("HIDE")} />
      <HudBtn icon={<List className="w-3.5 h-3.5" />} label="菜单" onClick={() => sendCmd("MENU")} />
      <HudBtn
        icon={
          state.isMuted ? (
            <VolumeX className="w-3.5 h-3.5 text-amber-400" />
          ) : (
            <Volume2 className="w-3.5 h-3.5" />
          )
        }
        label={state.isMuted ? "已静音" : "静音"}
        activeClass={state.isMuted ? "text-amber-300" : ""}
        onClick={() => sendCmd("MUTE_TOGGLE")}
      />
      <div className="w-px h-6 bg-white/15 mx-0.5" />
      <HudBtn
        icon={<ArchiveRestore className="w-3.5 h-3.5 text-teal-300" />}
        label="收起"
        activeClass="text-teal-300"
        onClick={() => sendCmd("SNAPSHOT_QUIT")}
      />
    </div>
  );

  return (
    <div
      onMouseEnter={() => setHovered(true)}
      onMouseLeave={() => setHovered(false)}
      className={`w-screen h-screen flex items-center px-1.5 transition-opacity duration-200 ${
        state.isDockedRight ? "justify-end" : "justify-start"
      } ${state.isExpanded || hovered ? "opacity-100" : "opacity-40"}`}
    >
      <div className="flex items-center gap-2">
        {state.isExpanded && state.isDockedRight && capsuleMenu}
        {orbButton}
        {state.isExpanded && !state.isDockedRight && capsuleMenu}
      </div>
    </div>
  );
};

const HudBtn: React.FC<{
  icon: React.ReactNode;
  label: string;
  activeClass?: string;
  onClick: () => void;
}> = ({ icon, label, activeClass = "", onClick }) => (
  <button
    type="button"
    onClick={onClick}
    className={`w-12 h-10 rounded-xl hover:bg-white/12 active:bg-white/20 flex flex-col items-center justify-center gap-0.5 transition cursor-pointer ${activeClass}`}
  >
    {icon}
    <span className="text-[10px] leading-none font-medium whitespace-nowrap">{label}</span>
  </button>
);
