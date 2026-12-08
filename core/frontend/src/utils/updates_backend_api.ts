import { useNixosUpdates } from '@/utils/updates_backend'
import * as VersionChooserDocker from '@/utils/version_chooser'
import * as VersionChooserNixos from '@/utils/version_chooser_nixos'

/** Restarting the core means a different endpoint depending on the backend. */
function restartCore(): Promise<void> {
  return (useNixosUpdates() ? VersionChooserNixos : VersionChooserDocker).restartCore()
}

export { restartCore }
