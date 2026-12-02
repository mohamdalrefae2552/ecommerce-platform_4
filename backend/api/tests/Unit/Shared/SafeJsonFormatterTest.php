<?php

declare(strict_types=1);

use App\Shared\Logging\SafeJsonFormatter;
use Monolog\Level;
use Monolog\LogRecord;

it('keeps correlation and error type without serializing secrets', function (): void {
    $formatter = new SafeJsonFormatter;
    $record = new LogRecord(
        datetime: new DateTimeImmutable,
        channel: 'stderr',
        level: Level::Error,
        message: 'password = synthetic-secret',
        context: [
            'exception' => new RuntimeException('Authorization: Bearer synthetic-token'),
            'password' => 'synthetic-secret',
            'request_id' => 'r6-example',
            'order_id' => '01JC41D4E5F6G7H8J9KAMBNCPQ',
        ],
    );

    $json = $formatter->format($record);

    expect($json)->not->toContain('synthetic-secret', 'synthetic-token')
        ->and(json_decode($json, true))->toMatchArray([
            'message' => 'application log',
            'request_id' => 'r6-example',
            'exception' => RuntimeException::class,
        ]);
});
