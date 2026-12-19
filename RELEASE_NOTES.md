## NotchPulse v5.7 (Build 522)

This update fixes the display flickering loop and crushed dark shadows from the previous build, and introduces a manual-first **Reference Calibration Standard** workflow in **Settings → Display**.

### 🐛 Bug Fixes
- **Fixed Screen Flickering Loop**: NotchPulse now checks the active color profile before applying any change and ignores self-triggered display notifications, completely eliminating screen flashes and high CPU usage.
- **Fixed Crushed Dark Shadows**: Softened Anti-Haze, Black Level, Gamma, and Contrast curves so shadows stay clean and detailed instead of turning overly dark. New external monitors are no longer automatically overridden unless you enable **Auto-Apply Reference**.
- **Automatic Legacy Cleanup**: Automatically clears the overly dark default profile created by Build 520.

### 🚀 What's New
- **Save & Apply Reference Standard**: Fine-tune any monitor (built-in Mac or external) until it looks right, click **Save as Reference**, and apply that exact calibration to other external monitors anytime with **Apply Reference** (or enable **Auto-Apply Reference to New External Displays**).
- **Persistent Per-Display Profiles**: Every monitor's settings and your saved Reference Standard remain safely stored across unplug/replug, sleep/wake, restarts, and app updates.
- **Automatic Brightness Fallback & Controls**: Smooth software brightness fallback for external monitors that lock hardware brightness, plus per-display toggles for **Software Brightness (Gamma LUT)** and **Intercept Brightness Keys (F1 / F2)**.
