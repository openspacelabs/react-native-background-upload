import { type CodegenTypes, type TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export interface Spec extends TurboModule {
  configure(options: CodegenTypes.UnsafeObject): void;
  enqueue(entry: CodegenTypes.UnsafeObject): Promise<string>;
  pause(scope: CodegenTypes.UnsafeObject): Promise<void>;
  resume(scope: CodegenTypes.UnsafeObject): Promise<void>;
  cancel(id: string): Promise<void>;
  setWifiOnly(enabled: boolean): Promise<void>;
  updateHeaders(patch: CodegenTypes.UnsafeObject): Promise<void>;
  getRequests(): CodegenTypes.UnsafeObject[];
  getUnacknowledgedEvents(): Promise<CodegenTypes.UnsafeObject[]>;
  ackEvents(ids: string[]): Promise<void>;
  takeDiagnostics(): Promise<CodegenTypes.UnsafeObject[]>;

  readonly onState: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>;
  readonly onProgress: CodegenTypes.EventEmitter<{
    id: string;
    bytesSent: number;
    totalBytes: number;
  }>;
  readonly onAttempt: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>;
  readonly onSettled: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>;
  readonly onNotification: CodegenTypes.EventEmitter<CodegenTypes.UnsafeObject>;
}

export default TurboModuleRegistry.getEnforcing<Spec>('RNFileUploader');
