<?php

declare(strict_types=1);

namespace App\Shared\Logging;

use App\Shared\Http\Middleware\RequestId;
use Monolog\Formatter\JsonFormatter;
use Monolog\LogRecord;
use Throwable;

/** Keep traceable operational fields without serializing requests or exceptions. */
final class SafeJsonFormatter extends JsonFormatter
{
    private const array MESSAGES = [
        'request completed',
        'outbox message published',
        'outbox publish failed',
        'worker started',
        'worker stopped',
        'message handled',
        'message failed, it will be retried',
        'message parked in the dead-letter queue: invalid',
        'message parked in the dead-letter queue: attempts exhausted',
        'Inventory call failed',
        'Initial stock not registered: the inventory did not answer.',
    ];

    public function format(LogRecord $record): string
    {
        $exception = $record->context['exception'] ?? null;
        $fields = [
            'time' => $record->datetime->format(DATE_ATOM),
            'level' => $record->level->getName(),
            'message' => in_array($record->message, self::MESSAGES, true) ? $record->message : 'application log',
            'exception' => $exception instanceof Throwable ? $exception::class : null,
            'request_id' => RequestId::validated($record->context['request_id'] ?? $record->extra['request_id'] ?? null),
        ];

        foreach (['queue', 'message_id', 'order_id', 'method'] as $key) {
            $value = $record->context[$key] ?? null;
            if (RequestId::validated($value) !== null) {
                $fields[$key] = $value;
            }
        }

        foreach (['attempt', 'status', 'grpc_code'] as $key) {
            $value = $record->context[$key] ?? null;
            if (is_int($value)) {
                $fields[$key] = $value;
            }
        }

        return parent::toJson(array_filter($fields, static fn (mixed $value): bool => $value !== null))."\n";
    }
}
