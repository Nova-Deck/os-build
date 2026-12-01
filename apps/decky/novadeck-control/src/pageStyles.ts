/* The full-screen calibration page (pages/GamepadCalibration.tsx). A routed page sits under
   Steam's own header bar, so it reserves that height; the drawing is centred and sized for a
   stick's ring and a trigger's bar side by side on a 7" landscape panel. */
export const pageStyles = `
      .novadeck-calibration-page {
        margin-top: 40px;
        padding: 16px 32px 32px;
        height: calc(100% - 40px);
        overflow-y: auto;
        box-sizing: border-box;
        text-align: center;
      }
      .novadeck-calibration-page h2 { margin: 0 0 8px; }
      .novadeck-calibration-page h3 { margin: 8px 0 4px; }
      .novadeck-calibration-page p { margin: 6px auto; max-width: 720px; }
      .novadeck-calibration-note { opacity: 0.7; font-size: 14px; }
      .novadeck-calibration-hint { opacity: 0.85; font-size: 15px; margin-top: 12px; }
      .novadeck-calibration-status { color: #ffc46b; }
      .novadeck-calibration-actions {
        display: flex;
        flex-direction: row;
        justify-content: center;
        gap: 12px;
        margin-top: 16px;
      }
      .novadeck-calibration-actions > * { width: auto; min-width: 200px; }
      .novadeck-pad-view {
        display: flex;
        flex-direction: row;
        justify-content: center;
        align-items: center;
        gap: 24px;
        margin: 12px 0;
      }
    `;
