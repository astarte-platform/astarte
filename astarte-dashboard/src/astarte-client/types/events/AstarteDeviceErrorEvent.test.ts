/* eslint-disable camelcase */
/*
  This file is part of Astarte.

  Copyright 2026 SECO Mind Srl

  Licensed under the Apache License, Version 2.0 (the "License");
  you may not use this file except in compliance with the License.
  You may obtain a copy of the License at

  http://www.apache.org/licenses/LICENSE-2.0

  Unless required by applicable law or agreed to in writing, software
  distributed under the License is distributed on an "AS IS" BASIS,
  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
  See the License for the specific language governing permissions and
  limitations under the License.
*/

import { describe, expect, it } from 'vitest';
import { AstarteDeviceErrorEvent } from './AstarteDeviceErrorEvent';

describe('AstarteDeviceErrorEvent', () => {
  const deviceId = 'f3048404-5867-4a0b-a67b-b8929e46a751';

  it('correctly parses interface_not_in_introspection error event', () => {
    const rawEvent = {
      device_id: deviceId,
      timestamp: '2026-12-05T12:00:00.000Z',
      event: {
        type: 'device_error',
        error_name: 'interface_not_in_introspection',
        metadata: {
          interface: 'org.astarte-platform.genericsensors.Values',
        },
      },
    };

    const parsedEvent = AstarteDeviceErrorEvent.fromJSON(rawEvent);

    expect(parsedEvent).toBeInstanceOf(AstarteDeviceErrorEvent);
    expect(parsedEvent.deviceId).toBe(deviceId);
    expect(parsedEvent.errorName).toBe('interface_not_in_introspection');
    expect(parsedEvent.metadata).toEqual({
      interface: 'org.astarte-platform.genericsensors.Values',
    });
  });

  it('correctly parses interface_loading_failed error event with major version', () => {
    const rawEvent = {
      device_id: deviceId,
      timestamp: '2026-12-05T12:00:00.000Z',
      event: {
        type: 'device_error',
        error_name: 'interface_loading_failed',
        metadata: {
          interface: 'org.astarte-platform.genericsensors.Values',
          interface_major_version: '1',
        },
      },
    };

    const parsedEvent = AstarteDeviceErrorEvent.fromJSON(rawEvent);

    expect(parsedEvent).toBeInstanceOf(AstarteDeviceErrorEvent);
    expect(parsedEvent.deviceId).toBe(deviceId);
    expect(parsedEvent.errorName).toBe('interface_loading_failed');
    expect(parsedEvent.metadata).toEqual({
      interface: 'org.astarte-platform.genericsensors.Values',
      interface_major_version: '1',
    });
  });

  it('throws validation error when error_name is invalid', () => {
    const rawEvent = {
      device_id: deviceId,
      timestamp: '2026-12-05T12:00:00.000Z',
      event: {
        type: 'device_error',
        error_name: 'unknown_unsupported_error',
        metadata: null,
      },
    };

    expect(() => AstarteDeviceErrorEvent.fromJSON(rawEvent)).toThrow();
  });
});
