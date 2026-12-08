/**
 * Which update backend this frontend should talk to.
 *
 * A NixOS vehicle replaces the container version chooser with one backed by
 * system generations. Both implementations are bundled and this only picks
 * between them.
 *
 * The choice cannot be compiled in: a NixOS guest runs the same image as a
 * Raspbian card, so the build cannot tell them apart. The `updates` service
 * knows, because it is the one that would be doing the updating, so it is asked
 * once at startup and the answer kept for every consumer.
 *
 * VITE_BLUEOS_UPDATES still wins when set, which is how a build that ships only
 * one backend avoids the probe.
 */
import axios from 'axios'

const DEPLOYMENT_URL = '/updates/v1.0/deployment'
const PROBE_TIMEOUT_MS = 5000

function override(): boolean | null {
  const configured = import.meta.env.VITE_BLUEOS_UPDATES
  if (configured === 'nixos') { return true }
  if (configured === 'docker') { return false }
  return null
}

let resolved: boolean | null = override()

/**
 * Resolves the backend once, before the app is imported, so that every consumer
 * can read it synchronously afterwards.
 *
 * Unreachable or unrecognised leaves the version chooser: Raspbian is what an
 * image without a NixOS host underneath normally runs on, and the version
 * chooser is the backend that exists there.
 */
async function resolveUpdatesBackend(): Promise<void> {
  if (resolved !== null) {
    return
  }

  try {
    const response = await axios.get(DEPLOYMENT_URL, { timeout: PROBE_TIMEOUT_MS })
    resolved = response.data?.system === 'nixos'
  } catch {
    resolved = false
  }
}

function useNixosUpdates(): boolean {
  return resolved === true
}

export { resolveUpdatesBackend, useNixosUpdates }
