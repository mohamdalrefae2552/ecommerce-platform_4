<?php

declare(strict_types=1);

namespace App\Shared\Messaging\Outbox;

use App\Shared\Http\Middleware\RequestId;
use App\Shared\Messaging\MessagePublisher;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Context;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Log;

/**
 * Transactional outbox (requirement 4, ADR-0015).
 *
 * `record` is called INSIDE the business transaction: the event row commits
 * or rolls back together with the order, so an event can neither be lost
 * nor announce an order that does not exist. The scheduler alone publishes
 * committed rows, so the HTTP request never waits on RabbitMQ.
 */
final readonly class Outbox
{
    public function __construct(private MessagePublisher $publisher) {}

    /**
     * @param  array<string, mixed>  $payload
     */
    public function record(string $type, array $payload): void
    {
        $requestId = RequestId::validated(Context::get(RequestId::CONTEXT_KEY));
        if ($requestId !== null) {
            $payload['_request_id'] = $requestId;
        }

        OutboxMessage::query()->create(['type' => $type, 'payload' => $payload]);
    }

    /**
     * Publishes committed pending rows, oldest
     * first. Rows are locked (SKIP LOCKED) so two relays never send the same
     * row at the same time. Returns the number of rows published.
     */
    public function relay(int $batch): int
    {
        return DB::transaction(function () use ($batch): int {
            $rows = OutboxMessage::query()
                ->whereNull('published_at')
                ->orderBy('created_at')
                ->orderBy('id')
                ->limit($batch)
                ->lock('FOR UPDATE SKIP LOCKED')
                ->get();

            foreach ($rows as $row) {
                $this->publish($row);
            }

            return $rows->count();
        });
    }

    public function prune(int $keepHours): int
    {
        $deleted = OutboxMessage::query()
            ->whereNotNull('published_at')
            ->where('published_at', '<', Carbon::now()->subHours($keepHours))
            ->delete();

        return is_int($deleted) ? $deleted : 0;
    }

    private function publish(OutboxMessage $row): void
    {
        $message = $row->toMessage();
        $this->publisher->publish($message);
        Log::info('outbox message published', [
            'request_id' => $message->correlationId,
            'message_id' => $message->id,
            'order_id' => $message->payload['order_id'] ?? null,
        ]);

        // A crash between broker confirmation and commit can cause redelivery.
        OutboxMessage::query()->whereKey($row->id)->whereNull('published_at')->update(['published_at' => Carbon::now()]);
    }
}
