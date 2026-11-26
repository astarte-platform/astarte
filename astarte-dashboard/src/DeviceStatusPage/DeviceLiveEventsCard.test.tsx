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

import React from 'react';
import { describe, expect, it, vi } from 'vitest';
import { render, screen, act } from '@testing-library/react';
import type AstarteClient from 'astarte-client';
import {
  AstarteDeviceErrorEvent,
  AstarteDeviceConnectedEvent,
  AstarteDeviceEvent,
} from 'astarte-client';

import DeviceLiveEventsCard, { deviceErrorNameToString } from './DeviceLiveEventsCard';

describe('deviceErrorNameToString', () => {
  it('correctly maps interface_not_in_introspection', () => {
    expect(deviceErrorNameToString('interface_not_in_introspection')).toBe(
      'Interface not in introspection',
    );
  });

  it('correctly maps interface_loading_failed', () => {
    expect(deviceErrorNameToString('interface_loading_failed')).toBe('Interface loading failed');
  });

  it('correctly maps standard device error names', () => {
    expect(deviceErrorNameToString('write_on_server_owned_interface')).toBe(
      'Write on a server owned interface',
    );
    expect(deviceErrorNameToString('invalid_interface')).toBe('Invalid interface');
    expect(deviceErrorNameToString('invalid_path')).toBe('Invalid path');
    expect(deviceErrorNameToString('mapping_not_found')).toBe('Mapping not found');
  });

  it('returns empty string for unknown error names', () => {
    expect(deviceErrorNameToString('non_existent_error')).toBe('');
  });
});

describe('DeviceLiveEventsCard component', () => {
  const deviceId = 'f3048404-5867-4a0b-a67b-b8929e46a751';

  const createMockAstarteClient = () => {
    let eventCallback: ((event: AstarteDeviceEvent) => void) | null = null;

    const mock = {
      addListener: vi.fn(),
      removeListener: vi.fn(),
      joinedRooms: new Set<string>(),
      joinRoom: vi.fn().mockImplementation((room: string) => Promise.resolve(room)),
      leaveRoom: vi.fn().mockImplementation((room: string) => Promise.resolve(room)),
      listenForEvents: vi.fn().mockImplementation((_room: string, cb) => {
        eventCallback = cb;
      }),
      registerVolatileTrigger: vi.fn().mockResolvedValue({}),
      dispatchTestEvent: (event: AstarteDeviceEvent) => {
        if (eventCallback) {
          eventCallback(event);
        }
      },
    } as unknown as AstarteClient & {
      dispatchTestEvent: (event: AstarteDeviceEvent) => void;
    };

    return mock;
  };

  it('renders the card header correctly', async () => {
    const mockClient = createMockAstarteClient();

    await act(async () => {
      render(<DeviceLiveEventsCard astarte={mockClient} deviceId={deviceId} />);
    });

    expect(screen.getByText('Device Live Events')).toBeDefined();
  });

  it('invokes onDeviceError when an AstarteDeviceErrorEvent is received', async () => {
    const mockClient = createMockAstarteClient();
    const handleDeviceError = vi.fn();

    await act(async () => {
      render(
        <DeviceLiveEventsCard
          astarte={mockClient}
          deviceId={deviceId}
          onDeviceError={handleDeviceError}
        />,
      );
    });

    const errorEvent = AstarteDeviceErrorEvent.fromJSON({
      device_id: deviceId,
      timestamp: '2026-12-05T12:00:00.000Z',
      event: {
        type: 'device_error',
        error_name: 'interface_not_in_introspection',
        metadata: {
          interface: 'org.astarte-platform.genericsensors.Values',
        },
      },
    });

    await act(async () => {
      mockClient.dispatchTestEvent(errorEvent);
    });

    expect(handleDeviceError).toHaveBeenCalledTimes(1);
    expect(handleDeviceError).toHaveBeenCalledWith(errorEvent);
  });

  it('invokes onDeviceConnected when an AstarteDeviceConnectedEvent is received', async () => {
    const mockClient = createMockAstarteClient();
    const handleDeviceConnected = vi.fn();

    await act(async () => {
      render(
        <DeviceLiveEventsCard
          astarte={mockClient}
          deviceId={deviceId}
          onDeviceConnected={handleDeviceConnected}
        />,
      );
    });

    const connectedEvent = AstarteDeviceConnectedEvent.fromJSON({
      device_id: deviceId,
      timestamp: '2026-12-05T12:00:00.000Z',
      event: {
        type: 'device_connected',
        device_ip_address: '192.168.1.42',
      },
    });

    await act(async () => {
      mockClient.dispatchTestEvent(connectedEvent);
    });

    expect(handleDeviceConnected).toHaveBeenCalledTimes(1);
    expect(handleDeviceConnected).toHaveBeenCalledWith(connectedEvent);
  });
});
