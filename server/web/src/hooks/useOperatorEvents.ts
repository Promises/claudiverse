import { useEffect, useRef } from "react";
import type { Channel } from "phoenix";
import { getSocket } from "../lib/socket";

export type OperatorEvent = Record<string, unknown>;

/**
 * The operator's events from one of the operator topics, each to the latest
 * `onEvent`: `host`, `host_spawn`, … on operator:events (the default);
 * seats asking for a human or for Trello write access on
 * operator:human_requests. One subscriber per topic, as useSession: a stale
 * channel left by StrictMode's mount → cleanup → mount is removed first.
 */
export function useOperatorEvents(
  token: string | null,
  events: readonly string[],
  onEvent: (event: string, payload: OperatorEvent) => void,
  topic: "operator:events" | "operator:human_requests" = "operator:events",
) {
  const handler = useRef(onEvent);
  useEffect(() => {
    handler.current = onEvent;
  });

  const names = events.join(" ");
  useEffect(() => {
    if (!token) return;
    const socket = getSocket(token);
    const sock = socket as unknown as { channels: Channel[]; remove: (c: Channel) => void };
    const stale = sock.channels?.find((c) => c.topic === topic);
    if (stale) sock.remove(stale);

    const channel = socket.channel(topic, {});
    for (const name of names.split(" ")) channel.on(name, (payload: OperatorEvent) => handler.current(name, payload));
    channel.join().receive("error", (err) => console.error(`${topic} join error:`, err));
    return () => {
      channel.leave();
    };
  }, [token, names, topic]);
}
