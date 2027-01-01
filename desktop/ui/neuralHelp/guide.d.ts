// SPDX-License-Identifier: GPL-3.0-or-later
export interface Guide {
  open(): void;
  finish(): void;
  completed(target: string): void;
  dispose(): void;
  update(documentKey: unknown, flags?: string[]): void;
}
export function createGuide(options: {
  editor: string;
  manual: (request: object) => Promise<unknown>;
  hub: (request: object) => Promise<unknown>;
  reveal?: (target: string) => void;
  resolve?: (target: string) => Element | null | undefined;
}): Guide;
