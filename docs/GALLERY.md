# SeaDive in action

[Overview](../README.md) · [Configuration](../mac/README.md) · [Privacy](../SECURITY.md)

## One request across two apps

[![Sample forecast copied into a note and highlighted](media/demo.gif)](https://raw.githubusercontent.com/onlinegill/sea-dive-mac/main/docs/media/demo.mp4)

[Watch the silent MP4 at full resolution](https://raw.githubusercontent.com/onlinegill/sea-dive-mac/main/docs/media/demo.mp4) or [open the final frame](media/task.png).

This is an excerpt from a real task run with the two sample apps. Only their windows and the assistant overlays appear. Forecast Reader shows an image of a fictional forecast. SeaDive reads 19°C, partly cloudy and 27 km/h, enters all three in Practice Notebook and circles the temperature. Run `./mac/demo.sh` to try it.

[![Full-size task result in Forecast Reader and Practice Notebook](media/task.png)](media/task.png)

The remaining screenshots show native views rendered with sample data. Provider names and connection examples illustrate the settings. They contain no sign-in details or real account information.

## Control the task

| Menu bar controls | Checklist |
| --- | --- |
| [![Menu showing Act mode and input switches](media/menu.png)](media/menu.png) | [![Checklist with two completed outcomes](media/checklist.png)](media/checklist.png) |

[![Floating panel showing the current step](media/progress.png)](media/progress.png)

Click the step to inspect its checklist. Press **Control–Space** to type a correction or add a follow-up while the assistant works.

## Speak and steer

[![Expanded listening bar wrapping a longer spoken instruction](media/listening.png)](media/listening.png)

[![Muted microphone with an unmute control](media/muted.png)](media/muted.png)

In the live log, **Transcript** gives each phrase a sequence number and time range. A trace connects it to actions and results.

[![Timecoded speech, a correction, a follow-up and an unfinished phrase](media/transcript.png)](media/transcript.png)

## Find the original request

Press **⌘Y** in SeaDive to see the words, speech times and checklist for an earlier task. In this example, the user corrected step three and SeaDive still completed step four. The 30-day setting is optional.

[![Task history with a spoken correction and four completed steps](media/memory.png)](media/memory.png)

## Inspect the decisions

[![Live log with sample events](media/log.png)](media/log.png)

[![Detail of a completed checklist with the task trace](media/event.png)](media/event.png)

## Pick the task mode

Select **Act** beside **Mac tasks** for model-driven voice and text. **Guide** and **Watch** run local commands.

[![Guide selected with a local command field and an explanation of how to switch to Act](media/guide.png)](media/guide.png)

## Configure a provider

[![OpenAI-compatible base URL, task model, Jev and capture settings](media/tuning.png)](media/tuning.png)

The OpenAI-compatible form supports a localhost URL and remote servers. The other choices use provider-specific sign-in or API credentials.

[![ChatGPT plan option](media/chatgpt.png)](media/chatgpt.png)

[![OpenAI API key option](media/openai.png)](media/openai.png)

[![Anthropic API key option](media/anthropic.png)](media/anthropic.png)

[![Optional TypeSafe Jev setup with its own key field](media/jev.png)](media/jev.png)

## Leave a screen note

[![Sample local screen note overlay](media/overlay.png)](media/overlay.png)
