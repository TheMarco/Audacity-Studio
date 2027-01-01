// SPDX-License-Identifier: GPL-3.0-or-later
export interface Selection { question: string; candidates: string[] }
export interface Status { installed: boolean; ready: boolean; enabled: boolean; available: boolean; revision: string }
export interface LocalSnapshot { changing: boolean; choosing: boolean; status: Status|null; issue: string }
export class LocalHelp {
  constructor(call: (request:object) => Promise<unknown>);
  readonly enabled: boolean;
  readonly title: string;
  snapshot: () => LocalSnapshot;
  subscribe: (listener: () => void) => () => void;
  watch(): () => void;
  refresh(): Promise<void>;
  cancel(): void;
  choose(selection:Selection, apply:(index:number)=>void): void;
  setEnabled(enabled:boolean): Promise<void>;
  manage(): Promise<void>;
}
export function mountLocalHelp(root:HTMLElement, model:LocalHelp, editor:string):()=>void;
