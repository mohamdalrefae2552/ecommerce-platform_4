<?php

declare(strict_types=1);

namespace App\Shared\Messaging\Console;

use App\Shared\Messaging\Outbox\Outbox;
use App\Shared\Messaging\PublishFailed;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\Config;
use Illuminate\Support\Facades\Log;

/**
 * Publishes committed outbox rows and prunes old published rows.
 */
final class RelayOutbox extends Command
{
    protected $signature = 'outbox:relay';

    protected $description = 'Publish pending outbox messages to RabbitMQ';

    public function handle(Outbox $outbox): int
    {
        try {
            $published = $outbox->relay(
                Config::integer('messaging.outbox.relay_batch'),
            );
        } catch (PublishFailed $e) {
            // The rows stay pending; the next run tries again.
            Log::warning('outbox publish failed', ['exception' => $e]);

            return self::FAILURE;
        }

        if ($published > 0) {
            $this->components->info($published.' pending message(s) published.');
        }

        $outbox->prune(Config::integer('messaging.outbox.keep_published_hours'));

        return self::SUCCESS;
    }
}
