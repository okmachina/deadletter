// The Worker entry point. `swift package worker-build` produces worker.mjs
// (WorkerKit's shim, the Swift fetch handler and the Durable Object classes);
// this module adds what WorkerKit has no Swift API for yet:
//
// - the `email` handler that Cloudflare Email Routing calls for inbound mail,
//   which hands the message to the Swift fetch handler on an internal path;
// - `globalThis.__flaremailSend`, which the Swift code uses to send through
//   the `send_email` binding (an EmailMessage must come from cloudflare:email).
import worker from "./worker.mjs";
import { EmailMessage } from "cloudflare:email";

export * from "./worker.mjs";

globalThis.__flaremailSend = async (binding, from, to, raw) => {
  await binding.send(new EmailMessage(from, to, new Uint8Array(raw)));
};

export default {
  fetch(request, env, ctx) {
    return worker.fetch(request, env, ctx);
  },

  async email(message, env, ctx) {
    // The Swift handler recognizes inbound mail by this property, which an
    // HTTP request can never set: the env inherits every real binding.
    const inboundEnv = Object.create(env, {
      __flaremailEmail: {
        value: { from: message.from, to: message.to, size: message.rawSize },
      },
    });
    const raw = await new Response(message.raw).arrayBuffer();
    const request = new Request("https://flaremail.internal/__flaremail/inbound", {
      method: "POST",
      body: raw,
      headers: { "content-type": "message/rfc822" },
    });
    const response = await worker.fetch(request, inboundEnv, ctx);

    if (response.status === 200) {
      const { forward = [] } = await response.json();
      for (const address of forward) {
        // Forwarding targets must be verified destination addresses.
        try {
          await message.forward(address);
        } catch (error) {
          console.error(`flaremail: forwarding to ${address} failed: ${error}`);
        }
      }
      return;
    }
    const reason = (await response.text()).trim();
    if (response.status >= 550 && response.status <= 554) {
      // A permanent failure: the sender's server bounces the message.
      message.setReject(reason);
      return;
    }
    // Anything else is temporary; throwing makes the sender retry later.
    throw new Error(`flaremail: delivery failed (${response.status}): ${reason}`);
  },
};
