import React from "react";
import ReactDOM from "react-dom/client";
import "./index.css";
import { FloatingBallApp } from "./FloatingBallApp";
import { MainBookshelfApp } from "./MainBookshelfApp";

const isBallWindow = new URLSearchParams(window.location.search).get("window") === "ball";

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(
  <React.StrictMode>
    {isBallWindow ? <FloatingBallApp /> : <MainBookshelfApp />}
  </React.StrictMode>
);
