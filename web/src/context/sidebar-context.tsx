// Copyright © 2026 Mochisoft OÜ
// SPDX-License-Identifier: AGPL-3.0-only
// This file is part of Mochi, licensed under the GNU AGPL v3 with the
// Mochi Application Interface Exception - see license.txt and license-exception.md.
import {
  createContext,
  useContext,
  useState,
  useCallback,
  type ReactNode,
} from 'react'

type SidebarContextValue = {
  feedId: string | null
  setFeedId: (id: string | null) => void
  newPostDialogOpen: boolean
  newPostFeedId: string | null
  openNewPostDialog: (feedId: string) => void
  closeNewPostDialog: () => void
  createFeedDialogOpen: boolean
  openCreateFeedDialog: () => void
  closeCreateFeedDialog: () => void
}

const SidebarContext = createContext<SidebarContextValue | null>(null)

export function SidebarProvider({ children }: { children: ReactNode }) {
  const [feedId, setFeedId] = useState<string | null>(null)
  const [newPostDialogOpen, setNewPostDialogOpen] = useState(false)
  const [newPostFeedId, setNewPostFeedId] = useState<string | null>(null)
  const [createFeedDialogOpen, setCreateFeedDialogOpen] = useState(false)

  const openNewPostDialog = useCallback((targetFeedId: string) => {
    setNewPostFeedId(targetFeedId)
    setNewPostDialogOpen(true)
  }, [])

  // The feed stays named after closing, which keeps the dialog mounted while
  // it animates out; the next opening names its own.
  const closeNewPostDialog = useCallback(() => {
    setNewPostDialogOpen(false)
  }, [])

  const openCreateFeedDialog = useCallback(() => {
    setCreateFeedDialogOpen(true)
  }, [])

  const closeCreateFeedDialog = useCallback(() => {
    setCreateFeedDialogOpen(false)
  }, [])

  return (
    <SidebarContext.Provider
      value={{
        feedId,
        setFeedId,
        newPostDialogOpen,
        newPostFeedId,
        openNewPostDialog,
        closeNewPostDialog,
        createFeedDialogOpen,
        openCreateFeedDialog,
        closeCreateFeedDialog,
      }}
    >
      {children}
    </SidebarContext.Provider>
  )
}

export function useSidebarContext() {
  const context = useContext(SidebarContext)
  if (!context) {
    throw new Error('useSidebarContext must be used within a SidebarProvider')
  }
  return context
}
